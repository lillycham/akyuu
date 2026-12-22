// ---- refs ------------------------------------------------------------------------

async function loadRefs() {
  try { if (!(await loadWhole()) || state.tab !== 'refs') return; }
  catch (e) { $('refs-notice').textContent = 'The refs could not be read: ' + e.message; return; }
  renderRefs();
}

function renderRefs() {
  const box = $('refs-list');
  box.replaceChildren();
  if (!state.refs) return;
  $('refs-notice').textContent = 'Each ref, newest value first. GC keeps the current value and ' + state.refs.kept + ' older generations.';
  if (!state.refs.refs.length) box.appendChild(el('p', { class: 'muted', text: 'There are no refs.' }));
  for (const r of state.refs.refs) {
    const card = el('div', { class: 'card' }, [el('h3', { text: r.name })]);
    if (r.error) { card.appendChild(el('p', { class: 'pill bad', text: r.error })); box.appendChild(card); continue; }
    const ol = el('ol', { class: 'timeline' });
    [r.current].concat(r.history).forEach((id, gen) => {
      const n = nodeInfo(id);
      const kept = gen <= state.refs.kept;
      ol.appendChild(el('li', { class: kept ? '' : 'notkept' }, [
        el('span', { class: 'gen' + (gen === 0 ? ' now' : ''), text: gen === 0 ? 'current ' : 'generation ' + gen + ' ' }),
        idLink(id),
        n ? el('div', { class: 'line' }, clip(n.line || '', 60)) : null,
        n && n.status !== 'head' && n.status !== 'superseded' ? el('span', { class: 'pill bad', text: n.status }) : null,
        kept ? null : el('span', { class: 'pill', text: 'GC does not keep it' })]));
    });
    card.appendChild(ol);
    box.appendChild(card);
  }
}

// ---- search ----------------------------------------------------------------------

async function runSearch(ev) {
  if (ev) ev.preventDefault();
  const q = $('s-q').value.trim();
  const out = $('search-results');
  if (!q) return;
  out.replaceChildren(el('p', { class: 'muted', text: 'searching' }));
  let r;
  try { r = await state.src.search(q, Number($('s-limit').value) || 10, Number($('s-hops').value) || 0); }
  catch (e) { out.replaceChildren(el('p', { class: 'pill bad', text: e.message })); return; }
  state.lastSearch = r;
  state.hits = new Set(r.matches.map(m => m.id));
  out.replaceChildren();
  // What the fuzzy step did: a word that the index does not have was searched as a prefix or a near term.
  for (const c of r.corrections || []) {
    if (c.kind === 'meaning') {
      out.appendChild(el('p', { class: 'notice' }, [el('span', { class: 'pill', text: 'by meaning' }), ' ' + c.count + ' of these were found by meaning, not by the words.']));
      continue;
    }
    if (c.kind === 'unavailable') {
      out.appendChild(el('p', { class: 'notice' }, [el('span', { class: 'pill', text: 'text only' }), ' The search by meaning did not run. ' + c.why]));
      continue;
    }
    out.appendChild(el('p', { class: 'notice' }, [el('span', { class: 'pill', text: c.kind === 'prefix' ? 'start of a word' : 'spelling' }),
      ' No word "' + c.word + '", so it was searched as ' + c.used.map(u => '"' + u + '"').join(' or ') + '.']));
  }
  if (!r.matches.length) out.appendChild(el('p', { class: 'muted', text: 'No matches.' }));
  const ul = el('ul', { class: 'plain hits' });
  for (const m of r.matches) {
    const snip = el('div', { class: 'snippet' });
    for (const part of snippetParts(m.snippet)) snip.appendChild(part.mark ? el('mark', { text: part.text }) : document.createTextNode(part.text));
    const li = el('li', {}, [idLink(m.id), m.supersededBy.length ? el('span', { class: 'pill', text: 'old version' }) : el('span', { class: 'pill now', text: 'current' }), snip]);
    if (m.supersededBy.length) li.setAttribute('class', 'old');
    for (const s of m.supersededBy) li.appendChild(el('div', { class: 'muted' }, ['superseded by ', idLink(s)]));
    ul.appendChild(li);
  }
  out.appendChild(ul);
  if (r.context && r.context.length) {
    out.appendChild(el('h3', { text: 'Near the hits (' + r.context.length + ')' }));
    const c = el('ul', { class: 'plain' });
    for (const id of r.context) c.appendChild(el('li', {}, [idLink(id)]));
    out.appendChild(c);
  }
}

function searchNotice() {
  const n = $('search-notice');
  n.className = 'notice';
  if (!state.src.live) { n.textContent = 'This is a static export: the page searches the bodies itself. It needs every word, and it does not match word stems.'; return; }
  const s = state.stats;
  if (s && s.cached !== s.memories) {
    n.className = 'notice warn';
    n.textContent = 'The text index (the cache) has ' + s.cached + ' memories, and the store has ' + s.memories + '. This view does not sync the cache. Run akyuu search or akyuu reindex to bring it up to date. See Health.';
  } else n.textContent = 'Search uses the text index of the cache. Current memories come before old versions.';
}

// ---- GC ----------------------------------------------------------------------------

async function loadGC() {
  try {
    // The plan and the trash depend on the time too, so they are not kept.
    const [plan, trash, fresh] = await Promise.all([state.src.plan(), state.src.trash(), loadWhole()]);
    if (!fresh || state.tab !== 'gc') return;
    state.plan = plan;
    state.trash = trash;
    const cut = state.whole.nodes.length > GC_ALL_LIMIT && !state.window.all;
    state.gcGraph = cut ? windowGraph(state.whole, state.window) : state.whole;
    $('gc-notice').textContent = cut
      ? 'The store is big, so the drawing shows the window of the Graph tab. The lists below have every planned memory.' : '';
    renderGC();
  } catch (e) {
    $('gc-summary').replaceChildren(el('span', { class: 'pill bad', text: 'The GC data could not be read: ' + e.message }));
  }
}

function renderGC() {
  const plan = state.plan, trash = state.trash;
  if (!plan) return;
  const doomed = new Set(plan.planned);
  const young = new Set(plan.young);
  const refRoots = new Set(plan.roots.refs), pins = new Set(plan.roots.pins);
  $('gc-summary').replaceChildren(
    el('span', { text: 'A run now (' + fmtTime(plan.now) + ') would collect' }),
    el('span', { class: 'tally ' + (doomed.size ? 'bad' : 'good'), text: String(doomed.size) }),
    el('span', { class: 'muted', text: 'of ' + plan.nodes + ' memories. ' + count(young.size, 'is young', 'are young') + ', ' + count(refRoots.size, 'is held by a ref', 'are held by refs') + ', ' + count(pins.size, 'is pinned', 'are pinned') + '. Policy: keep ' +
      plan.policy.keepGenerations + ' older generations, a grace period of ' + ago(plan.policy.gracePeriod * 1000) + ', trash for ' + ago(plan.policy.trashTTL * 1000) + '.' }));
  legend($('gc-legend'), state.gcGraph, [el('span', { text: 'red dashed: in the plan · ◆ held by a ref · ● pinned · ✦ young. Click a node to see why it stays.' })]);
  const rootMark = (id) => [refRoots.has(id) ? '◆' : '', pins.has(id) ? '●' : '', young.has(id) ? '✦' : ''].join('');
  drawGraph($('gc-canvas'), state.gcGraph, { marks: refMarks(), doomed: doomed, rootMark: rootMark, onClick: (id) => { state.selected = id; showExplain(id); renderGC(); } });
  const lists = $('gc-lists');
  lists.replaceChildren();
  const card = (title, rows, empty, head) => {
    const c = el('div', { class: 'card' }, [el('h3', { text: title + ' (' + rows.length + ')' })]);
    if (!rows.length) { c.appendChild(el('p', { class: 'muted', text: empty })); return c; }
    const t = el('table', { class: 'list' });
    if (head) t.appendChild(el('tr', {}, head.map(h => el('th', { text: h }))));
    for (const r of rows) t.appendChild(el('tr', {}, r.map(x => el('td', {}, [x]))));
    c.appendChild(t);
    return c;
  };
  const shortSpan = (id) => el('span', { class: 'mono', text: shortId(id), title: id });
  lists.appendChild(card('In the plan', plan.planned.map(id => [idLink(id), (nodeInfo(id) || {}).line || '']), 'A run now collects nothing.'));
  if (trash) {
    lists.appendChild(card('Trash', trash.trash.map(t => [shortSpan(t.id), fmtTime(t.movedAt), fmtTime(t.deleteAfter)]), 'The trash is empty.', ['id', 'moved', 'deleted after']));
    lists.appendChild(card('Tombstones', trash.tombstones.map(t => [shortSpan(t.id), fmtTime(t.prunedAt)]), 'GC has deleted nothing yet.', ['id', 'pruned']));
    lists.appendChild(card('Pins', trash.pins.map(t => [idLink(t.id), t.inStore ? 'in the store' : el('span', { class: 'pill bad', text: 'not in the store' })]), 'Nothing is pinned.'));
  }
}

// ---- health ------------------------------------------------------------------------

function showHealth() {
  if (state.verifyFingerprint === null) return loadHealth();
  if (state.verifyFingerprint !== (state.stats && state.stats.fingerprint)) {
    $('h-note').textContent = ' The store changed after this report. Run verify again to see the change.';
  }
}

async function loadHealth() {
  const box = $('health');
  box.replaceChildren(el('p', { class: 'pad muted', text: 'Verify reads and hashes every object. This can take a while on a big store.' }));
  let v;
  try { v = await state.src.verify(); } catch (e) { box.replaceChildren(el('p', { class: 'pill bad', text: e.message })); return; }
  state.verifyFingerprint = state.stats ? state.stats.fingerprint : '';
  $('h-note').textContent = state.src.live ? ' Verified at ' + new Date().toLocaleTimeString() + '.' : ' From the export.';
  box.replaceChildren();
  const list = (title, items, render, emptyText, bad) => {
    const c = el('div', { class: 'card' + (items.length && bad ? ' sev-problem' : '') }, [el('h3', {}, [title + ' ', el('span', { class: 'pill ' + (items.length ? (bad ? 'bad' : '') : 'good'), text: String(items.length) })])]);
    if (!items.length) c.appendChild(el('p', { class: 'muted', text: emptyText }));
    const ul = el('ul', { class: 'plain' });
    for (const x of items.slice(0, 200)) ul.appendChild(el('li', {}, render(x)));
    if (items.length > 200) ul.appendChild(el('li', { class: 'muted', text: '… and ' + (items.length - 200) + ' more' }));
    c.appendChild(ul);
    return c;
  };
  const s = state.stats || {};
  const num = (x) => (x == null ? '?' : String(x));
  box.appendChild(el('div', { class: 'card ' + (v.ok ? 'sev-ok' : 'sev-problem') }, [
    el('h3', {}, ['Verify ', el('span', { class: 'pill ' + (v.ok ? 'good' : 'bad'), text: v.ok ? 'ok' : 'problems found' })]),
    el('p', { text: 'Checked ' + v.checked + ' objects. The store has ' + v.counts.stored + ' objects and the cache ' + v.counts.cached + ' memories. Refs: ' + num(s.refs) +
      ', pins: ' + num(s.pins) + ', trash: ' + num(s.trash) + ', tombstones: ' + num(s.tombstones) + '.' })]));
  box.appendChild(el('div', { class: 'card ' + (v.drift.inSync ? 'sev-ok' : 'sev-problem') }, [
    el('h3', {}, ['Cache and store ', el('span', { class: 'pill ' + (v.drift.inSync ? 'good' : 'bad'), text: v.drift.inSync ? 'in sync' : 'drift' })]),
    el('p', { class: 'muted', text: v.drift.inSync ? 'The cache has exactly the memories of the store.' :
      'The cache does not match the store. akyuu search, gc and reindex bring it up to date. This view does not.' })]));
  const ids = (x) => [idLink(x)];
  box.appendChild(list('Only in the store, not in the cache', v.drift.storeOnly, ids, 'None.', true));
  box.appendChild(list('Only in the cache, not in the store', v.drift.cacheOnly, ids, 'None.', true));
  box.appendChild(list('Corrupt objects', v.corrupt, ids, 'None: every object hashes to its name.', true));
  box.appendChild(list('Unreadable objects', v.unreadable, (x) => [idLink(x.id), ' ' + x.why], 'None.', true));
  box.appendChild(list('Missing edge targets', v.missing, ids, 'None.', true));
  box.appendChild(list('In the trash, waiting for the TTL (this is normal)', v.trashed, ids, 'None.', false));
  box.appendChild(list('Pruned edge targets (this is normal)', v.pruned, ids, 'None.', false));
  box.appendChild(list('Bad refs', v.badRefs, (x) => [x.name + ': ' + x.why], 'None.', true));
  box.appendChild(list('Refs to a missing object', v.refsToMissing, (x) => [x.name + ' → ', idLink(x.id)], 'None.', true));
}
