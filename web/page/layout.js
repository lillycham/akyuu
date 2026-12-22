// A small binary heap, for the order of the layout.
function Heap(less) { this.a = []; this.less = less; }
Heap.prototype.push = function (x) {
  const a = this.a; a.push(x); let i = a.length - 1;
  while (i > 0) { const p = (i - 1) >> 1; if (!this.less(a[i], a[p])) break; [a[i], a[p]] = [a[p], a[i]]; i = p; }
};
Heap.prototype.pop = function () {
  const a = this.a; const top = a[0]; const last = a.pop();
  if (a.length) {
    a[0] = last; let i = 0;
    for (;;) {
      const l = 2 * i + 1, r = l + 1; let m = i;
      if (l < a.length && this.less(a[l], a[m])) m = l;
      if (r < a.length && this.less(a[r], a[m])) m = r;
      if (m === i) break; [a[i], a[m]] = [a[m], a[i]]; i = m;
    }
  }
  return top;
};
Heap.prototype.size = function () { return this.a.length; };

// Order the columns so that the edges are short: the sum over all edges of
// the distance between their two columns is small. `adj[c]` maps each linked
// column to the number of edges. This is a linear arrangement problem. Two
// steps: barycenter sweeps (each column goes to the mean place of its
// neighbours), then swaps of neighbours that help. The result is never worse
// than the order in time, and it is the same every time. Returns, for each
// column, its new place.
function orderColumns(ncol, adj) {
  const cost = (pos) => {
    let s = 0;
    for (let c = 0; c < ncol; c++) for (const [d, w] of adj[c]) if (d > c) s += w * Math.abs(pos[c] - pos[d]);
    return s;
  };
  const ids = Array.from({ length: ncol }, (_, i) => i);
  let pos = ids.slice(), best = pos.slice(), bestCost = cost(pos);
  for (let sweep = 0; sweep < 10; sweep++) {
    const bary = pos.map((p, c) => {
      let w = 0, s = 0;
      for (const [d, k] of adj[c]) { w += k; s += k * pos[d]; }
      return w ? s / w : p;
    });
    const next = new Array(ncol);
    ids.slice().sort((x, y) => bary[x] - bary[y] || pos[x] - pos[y]).forEach((c, i) => { next[c] = i; });
    pos = next;
    const k = cost(pos);
    if (k < bestCost) { bestCost = k; best = pos.slice(); }
  }
  pos = best.slice();
  const at = new Array(ncol);
  pos.forEach((p, c) => { at[p] = c; });
  for (let pass = 0; pass < 6; pass++) {
    let moved = false;
    for (let i = 0; i + 1 < ncol; i++) {
      const u = at[i], v = at[i + 1];
      let delta = 0;
      for (const [n, w] of adj[u]) if (n !== v) delta += w * (Math.abs(pos[n] - (i + 1)) - Math.abs(pos[n] - i));
      for (const [n, w] of adj[v]) if (n !== u) delta += w * (Math.abs(pos[n] - i) - Math.abs(pos[n] - (i + 1)));
      if (delta < 0) { at[i] = v; at[i + 1] = u; pos[u] = i + 1; pos[v] = i; moved = true; }
    }
    if (!moved) break;
  }
  return pos;
}

// The layered layout. Edges point from a newer memory to an older one, so
// the graph is a DAG and needs no force layout:
//
// 1. Order: newest first, but a node always comes after every node that
//    points at it (Kahn's algorithm, with the created time as priority).
// 2. Chains: a memory and the memory that it supersedes share a lane. In a
//    fork the first (newest) source keeps the lane, and the other one gets
//    its own: the fork is a branch.
// 3. Columns: the chains are packed into columns. Two chains share a
//    column when their spans in the order do not overlap.
// 4. Rows: go down the order. A node starts a new row if its column is
//    taken in the current row, or if it has an edge to a node in it. So
//    time runs down and every edge points down.
// 5. Column order: the rows do not depend on which column is which, so the
//    columns can change places now. Edges between far columns cross more
//    gutters and more lines. So the columns are ordered to make the edges
//    short (see orderColumns). A chain stays in its column, and each cell
//    still holds one node. `opts.reorder === false` skips this step.
//
// `opts.maxColumns` makes a compact layout. Step 3 gives one column to each
// chain that is alive at the same time, and most chains start at the top, so
// a graph of many short chains is wide and short. With a limit, the chains
// are stacked in at most that many columns (packChains), between step 4 and
// step 5, and the graph gets taller and narrower.

// Stack the chains of a layout in at most K columns.
//
// The rows of a chain keep their distances (a chain moves as a whole), so a
// chain stays in one column and every edge inside it is as it was. A chain
// moves down until it is below the chain above it in its column, and below
// each node that points at one of its nodes. The chains are placed in an
// order where a chain comes after the chains that point at it, so every
// edge between chains still points down.
//
// Two chains that point at each other (an edge each way, in different nodes)
// cannot be put one under the other. Such a chain, and a chain that cannot
// be moved because it must stay above a pinned chain, is pinned: it keeps its
// rows, and so a column of its own (shared only with pinned chains that do
// not overlap it). The result can have more than K columns then, never fewer
// rows than the by-time layout needs for them.
//
// Returns the new place of each node and the number of columns, or null if
// the layout needs no packing.
function packChains(chains, pos, graph, K) {
  const info = chains.map((ids, c) => {
    const rows = ids.map(id => pos.get(id).row);
    const min = Math.min.apply(null, rows);
    return { c: c, ids: ids, rel: rows.map(r => r - min), min: min, len: Math.max.apply(null, rows) - min + 1, off: 0, col: -1 };
  });
  const at = new Map();
  for (const ci of info) ci.ids.forEach((id, i) => at.set(id, { ci: ci, i: i }));
  const into = info.map(() => []), outof = info.map(() => []);
  for (const e of graph.edges) {
    const s = at.get(e.src), d = at.get(e.dst);
    if (!s || !d || s.ci === d.ci) continue;
    outof[s.ci.c].push({ s: s, d: d });
    into[d.ci.c].push({ s: s, d: d });
  }
  // One try with a set of pinned chains. Returns { ok: true } or the chains
  // to pin and try again.
  function attempt(pinned) {
    // The pinned chains: their own rows, columns by their spans.
    const pinCols = [];   // the last row of each pinned column
    for (const ci of info.filter(x => pinned.has(x.c)).sort((a, b) => a.min - b.min || a.c - b.c)) {
      let col = pinCols.findIndex(end => end < ci.min);
      if (col < 0) { col = pinCols.length; pinCols.push(-1); }
      pinCols[col] = ci.min + ci.len - 1;
      ci.off = ci.min; ci.col = col;
    }
    const stackCols = Math.max(1, K - pinCols.length);
    const bottom = new Array(stackCols).fill(-1);
    // Order the others: a chain after the chains that point at it.
    const rest = info.filter(x => !pinned.has(x.c));
    const waiting = new Map(rest.map(ci => [ci.c, new Set(into[ci.c].filter(x => !pinned.has(x.s.ci.c)).map(x => x.s.ci.c)).size]));
    const ready = rest.filter(ci => waiting.get(ci.c) === 0).sort((a, b) => a.min - b.min || a.c - b.c);
    const done = new Set();
    const queue = ready.slice();
    let placed = 0;
    while (queue.length) {
      queue.sort((a, b) => a.min - b.min || a.c - b.c);
      const ci = queue.shift();
      let lb = 0, ub = Infinity;
      for (const x of into[ci.c]) lb = Math.max(lb, x.s.ci.off + x.s.ci.rel[x.s.i] + 1 - ci.rel[x.d.i]);
      for (const x of outof[ci.c]) if (pinned.has(x.d.ci.c)) ub = Math.min(ub, x.d.ci.off + x.d.ci.rel[x.d.i] - 1 - ci.rel[x.s.i]);
      let best = -1, start = Infinity;
      for (let k = 0; k < stackCols; k++) {
        const s = Math.max(bottom[k] + 1, lb);
        if (s < start) { start = s; best = k; }
      }
      if (best < 0 || start > ub) return { ok: false, pin: [ci.c] };
      ci.off = start; ci.col = pinCols.length + best;
      bottom[best] = start + ci.len - 1;
      done.add(ci.c); placed++;
      for (const x of outof[ci.c]) {
        const d = x.d.ci;
        if (pinned.has(d.c) || done.has(d.c) || !waiting.has(d.c)) continue;
        const left = new Set(into[d.c].filter(y => !pinned.has(y.s.ci.c) && !done.has(y.s.ci.c)).map(y => y.s.ci.c)).size;
        waiting.set(d.c, left);
        if (left === 0 && queue.indexOf(d) < 0) queue.push(d);
      }
    }
    if (placed < rest.length) {
      // Some chains were never ready: they point at each other, or at a chain
      // that does. Pin the oldest of them, and try again. After many tries,
      // pin them all, so that the work stays small.
      const left = rest.filter(ci => !done.has(ci.c)).sort((a, b) => a.min - b.min || a.c - b.c);
      return { ok: false, pin: tries >= MAX_TRIES ? left.map(ci => ci.c) : [left[0].c] };
    }
    return { ok: true };
  }
  const MAX_TRIES = 40;
  let tries = 0;
  const pinned = new Set();
  for (;;) {
    tries++;
    const r = attempt(pinned);
    if (r.ok) break;
    for (const c of r.pin) pinned.add(c);
  }
  // The used columns, in order, with no gap.
  const used = Array.from(new Set(info.map(ci => ci.col))).sort((a, b) => a - b);
  const newCol = new Map(used.map((c, i) => [c, i]));
  const out = new Map();
  let rows = 0;
  for (const ci of info) {
    ci.ids.forEach((id, i) => {
      const row = ci.off + ci.rel[i];
      rows = Math.max(rows, row + 1);
      out.set(id, { col: newCol.get(ci.col), row: row, seq: pos.get(id).seq });
    });
  }
  return { pos: out, columns: used.length, rows: rows };
}

function layout(graph, opts) {
  const byId = new Map();
  for (const n of graph.nodes) byId.set(n.id, n);
  const ins = new Map(), outs = new Map();
  for (const n of graph.nodes) { ins.set(n.id, []); outs.set(n.id, []); }
  for (const e of graph.edges) {
    if (!byId.has(e.src) || !byId.has(e.dst) || e.src === e.dst) continue;
    outs.get(e.src).push(e);
    ins.get(e.dst).push(e);
  }
  // 1. order
  const waiting = new Map();
  for (const n of graph.nodes) waiting.set(n.id, new Set(ins.get(n.id).map(e => e.src)).size);
  const heap = new Heap((a, b) => newestFirst(a, b) < 0);
  for (const n of graph.nodes) if (waiting.get(n.id) === 0) heap.push(n);
  const order = [];
  const placed = new Set();
  while (heap.size()) {
    const n = heap.pop();
    if (placed.has(n.id)) continue;
    placed.add(n.id); order.push(n);
    const seen = new Set();
    for (const e of outs.get(n.id)) {
      if (seen.has(e.dst)) continue;
      seen.add(e.dst);
      const w = waiting.get(e.dst) - 1;
      waiting.set(e.dst, w);
      if (w === 0) heap.push(byId.get(e.dst));
    }
  }
  if (order.length < graph.nodes.length) {
    // A cycle cannot happen with content addresses, but do not lose nodes.
    for (const n of graph.nodes.slice().sort(newestFirst)) if (!placed.has(n.id)) { placed.add(n.id); order.push(n); }
  }
  const seq = new Map();
  order.forEach((n, i) => seq.set(n.id, i));
  // 2. chains
  const chainOf = new Map();
  const chains = [];
  for (const n of order) {
    if (!chainOf.has(n.id)) { chainOf.set(n.id, chains.length); chains.push([n.id]); }
    const c = chainOf.get(n.id);
    const olds = outs.get(n.id).filter(e => e.kind === 'supersedes' && !chainOf.has(e.dst))
      .map(e => e.dst).sort((a, b) => seq.get(a) - seq.get(b));
    if (olds.length) { chainOf.set(olds[0], c); chains[c].push(olds[0]); }
  }
  // 3. columns
  const spans = chains.map((ids, c) => {
    let from = Infinity, to = -Infinity;
    for (const id of ids) { const s = seq.get(id); if (s < from) from = s; if (s > to) to = s; }
    return { c: c, from: from, to: to };
  }).sort((a, b) => a.from - b.from || a.c - b.c);
  const colEnd = [];
  const colOfChain = new Map();
  for (const sp of spans) {
    let col = colEnd.findIndex(end => end < sp.from);
    if (col < 0) { col = colEnd.length; colEnd.push(sp.to); } else colEnd[col] = sp.to;
    colOfChain.set(sp.c, col);
  }
  // 4. rows
  const pos = new Map();
  let row = 0, usedCols = new Set(), inRow = new Set();
  for (const n of order) {
    const col = colOfChain.get(chainOf.get(n.id));
    const linked = ins.get(n.id).some(e => inRow.has(e.src));
    if (usedCols.has(col) || linked) { row++; usedCols = new Set(); inRow = new Set(); }
    usedCols.add(col); inRow.add(n.id);
    pos.set(n.id, { col: col, row: row, seq: seq.get(n.id) });
  }
  // 4b. a compact layout: stack the chains in at most maxColumns columns
  let rowsUsed = order.length ? row + 1 : 0;
  let columnsUsed = colEnd.length;
  if (opts && opts.maxColumns >= 1 && colEnd.length > opts.maxColumns && order.length) {
    const packed = packChains(chains, pos, graph, opts.maxColumns);
    // Chains that point at each other stay in their own columns. If that
    // leaves more columns than the limit, the by-time layout is better.
    if (packed.columns <= opts.maxColumns) {
      for (const [id, p] of packed.pos) pos.set(id, p);
      rowsUsed = packed.rows;
      columnsUsed = packed.columns;
    }
  }
  // 5. column order
  const ncol = Math.max(columnsUsed, 1);
  let colAt = null;   // the column that each old column becomes
  if (!(opts && opts.reorder === false) && ncol > 2) {
    const adj = [];
    for (let c = 0; c < ncol; c++) adj.push(new Map());
    for (const e of graph.edges) {
      const a = pos.get(e.src), b = pos.get(e.dst);
      if (!a || !b || a.col === b.col) continue;
      adj[a.col].set(b.col, (adj[a.col].get(b.col) || 0) + 1);
      adj[b.col].set(a.col, (adj[b.col].get(a.col) || 0) + 1);
    }
    colAt = orderColumns(ncol, adj);
    for (const [id, p] of pos) pos.set(id, { col: colAt[p.col], row: p.row, seq: p.seq });
  }
  return { pos: pos, order: order.map(n => n.id), columns: ncol, colAt: colAt,
           rows: rowsUsed, chains: chains };
}
