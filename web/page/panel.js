// ---- the side panel ---------------------------------------------------------

let panelSeq = 0;
function panel() { const p = $('panel'); p.hidden = false; p.replaceChildren(); return p; }
function closePanel() { panelSeq++; $('panel').hidden = true; state.selected = null; redrawCurrent(); }

function selectNode(id) {
  state.selected = id;
  if (state.tab === 'gc') showExplain(id); else showMemory(id);
  redrawCurrent();
}

function panelHeader(p, title, id, seed) {
  p.appendChild(el('button', { class: 'close', text: 'Close', onclick: closePanel }));
  if (id) p.appendChild(sealEl(seed || id, 40));
  p.appendChild(el('h2', { text: title }));
  if (id) p.appendChild(el('div', { class: 'mono muted', text: id }));
}

async function showMemory(id) {
  const seq = ++panelSeq;
  const p = panel();
  panelHeader(p, 'Memory ' + shortId(id), id, sealSeed(id, []));
  p.appendChild(el('p', { class: 'muted', text: 'loading' }));
  // The graph knows the first line and the status of each neighbour.
  const known = loadWhole().catch(() => false);
  let m;
  try { m = await state.src.memory(id); await known; } catch (e) {
    await known;
    if (seq !== panelSeq || state.selected !== id) return;
    const q = panel();
    panelHeader(q, 'Not a stored memory', id, sealSeed(id, []));
    const n = nodeInfo(id);
    if (n && n.status === 'pruned') q.appendChild(el('p', { text: 'GC deleted this memory at ' + fmtTime(n.prunedAt) + '. A newer memory still has an edge to it.' }));
    else if (n && n.status === 'missing') q.appendChild(el('p', { text: 'An edge points here, but the store has no such object and no tombstone. Verify reports this as missing.' }));
    q.appendChild(el('p', { class: 'muted', text: e.message }));
    q.appendChild(actions(id));
    return;
  }
  if (seq !== panelSeq || state.selected !== id) return;
  const q = panel();
  panelHeader(q, m.kind + ' by ' + m.agent, m.id, sealSeed(m.id, m.refs));
  const pill = el('span', { class: 'pill' + (m.status === 'head' ? ' good' : ''), text: m.status === 'head' ? 'current' : 'superseded' });
  const refsText = m.refs.length ? m.refs.map(r => r.name + (r.generation ? ' (generation ' + r.generation + ')' : ' (current)')).join(', ') : 'none';
  const rows = [
    ['status', pill],
    ['created', fmtTime(m.created)],
    ['in store since', m.storedAt ? fmtTime(m.storedAt) : '?'],
    ['refs', refsText],
  ];
  const t = el('table');
  for (const [k, v] of rows) t.appendChild(el('tr', {}, [el('td', { text: k }), el('td', {}, [v])]));
  q.appendChild(t);
  q.appendChild(actions(id));
  q.appendChild(el('pre', { class: 'body', text: m.body }));
  q.appendChild(el('h2', { text: 'Edges' }));
  if (!m.edges.length) q.appendChild(el('p', { class: 'muted', text: 'This memory has no edges.' }));
  const ul = el('ul', { class: 'plain' });
  for (const e of m.edges) {
    const n = nodeInfo(e.id);
    ul.appendChild(el('li', {}, [
      el('span', { class: 'muted', text: e.dir === 'out' ? 'this ' + e.kind + ' ' : e.kind + ' this: ' }),
      idLink(e.id), n && n.line ? el('span', { class: 'muted', text: ' ' + n.line.slice(0, 50) }) : null,
      n && (n.status === 'missing' || n.status === 'pruned') ? el('span', { class: 'pill bad', text: n.status }) : null]));
  }
  q.appendChild(ul);
  const links = m.links || [];
  if (links.length) {
    q.appendChild(el('h2', { text: 'Links to refs' }));
    const lu = el('ul', { class: 'plain' });
    for (const l of links) {
      const ref = el('a', { class: 'link', href: '#wiki/' + l.ref, text: l.ref });
      lu.appendChild(el('li', {}, l.dir === 'out'
        ? [el('span', { class: 'muted', text: 'this is about ' }), ref, el('span', { class: 'muted', text: ', now ' }),
           l.id ? idLink(l.id) : el('span', { class: 'pill bad', text: 'no such ref' })]
        : [idLink(l.id), el('span', { class: 'muted', text: ' is about ' }), ref, el('span', { class: 'muted', text: ', which names this' })]));
    }
    q.appendChild(lu);
  }
}

function actions(id) {
  return el('p', {}, [
    el('button', { text: 'Focus the graph here', onclick: () => { state.view = 'history'; $('f-view').value = 'history'; state.window.focus = id; state.window.all = false; $('w-all').checked = false; switchTab('graph'); } }),
    ' ',
    el('button', { text: 'Why is this alive?', onclick: () => showExplain(id) }),
  ]);
}

async function showExplain(id) {
  const seq = ++panelSeq;
  const p = panel();
  panelHeader(p, 'GC: ' + shortId(id), id, sealSeed(id, []));
  let w;
  try { w = await state.src.explain(id); } catch (e) {
    if (seq !== panelSeq) return;
    p.appendChild(el('p', { text: e.message }));
    return;
  }
  if (seq !== panelSeq) return;
  const verdict = !w.isNode ? 'This is not a memory in the graph.' : w.live ? 'GC keeps it.' : 'Nothing keeps it: the next GC run moves it to trash.';
  p.appendChild(el('p', {}, [el('span', { class: 'pill ' + (w.live ? 'good' : 'bad'), text: w.live ? 'live' : 'garbage' }), ' ' + verdict]));
  if (w.storedAt) p.appendChild(el('p', { class: 'muted', text: 'In the store since ' + fmtTime(w.storedAt) }));
  p.appendChild(el('h2', { text: w.reasons.length ? 'Why it stays' : 'No reason to stay' }));
  const ul = el('ul', { class: 'plain' });
  for (const r of w.reasons) {
    let item = null;
    if (r.reason === 'ref') item = el('li', { text: 'A ref holds it: ' + (r.refs.length ? r.refs.map(x => x.name + (x.generation ? ' (generation ' + x.generation + ')' : ' (current)')).join(', ') : 'a ref value') + '.' });
    else if (r.reason === 'pin') item = el('li', { text: 'It is pinned.' });
    else if (r.reason === 'temp') item = el('li', { text: 'It is a temporary root of the run.' });
    else if (r.reason === 'young') item = el('li', { text: 'It is young: ' + (r.ageSeconds == null ? 'its age is not known' : 'it came into the store ' + ago(r.ageSeconds * 1000) + ' ago') + ', and the grace period is ' + ago(r.gracePeriod * 1000) + '.' });
    else if (r.reason === 'edge') item = el('li', {}, ['The live memory ', idLink(r.from), ' has an ' + r.kind + ' edge to it.']);
    if (item) ul.appendChild(item);
  }
  p.appendChild(ul);
  if (w.path.length) {
    p.appendChild(el('h2', { text: 'One chain from a root' }));
    const ol = el('ol', { class: 'plain' });
    for (const s of w.path) ol.appendChild(el('li', {}, [idLink(s.id), el('span', { class: 'muted', text: ' — ' + s.kind + ' →' })]));
    ol.appendChild(el('li', {}, [idLink(id), el('span', { class: 'muted', text: ' (this one)' })]));
    p.appendChild(ol);
  }
  p.appendChild(el('p', {}, [el('button', { text: 'Show the memory', onclick: () => showMemory(id) })]));
}
