// ---- tabs, polling, start ------------------------------------------------------------

const TABS = ['wiki', 'graph', 'refs', 'search', 'gc', 'check', 'health'];

function switchTab(tab) {
  state.tab = tab;
  for (const b of document.querySelectorAll('#tabs button')) b.setAttribute('aria-selected', String(b.dataset.tab === tab));
  for (const v of document.querySelectorAll('.view')) v.hidden = v.id !== 'view-' + tab;
  if (tab === 'wiki') {
    if (state.wikiPage && location.hash !== '#wiki/' + state.wikiPage) history.replaceState(null, '', '#wiki/' + state.wikiPage);
    if (state.pages === null) loadWiki(); else { renderWikiNav(); renderWikiPage(); }
  } else if (location.hash !== '#' + tab) history.replaceState(null, '', '#' + tab);
  if (tab === 'gc') loadGC();
  if (tab === 'health' && state.verifyFingerprint === null) loadHealth();
  if (tab === 'check') renderCheck();
  if (tab === 'search') searchNotice();
  if (tab === 'refs') renderRefs();
  if (tab === 'graph') renderGraph();
}

function redrawCurrent() {
  if (state.tab === 'graph') renderGraph();
  else if (state.tab === 'gc') renderGC();
}

async function refreshAll() {
  try { state.refs = await state.src.refs(); } catch (e) { state.refs = { kept: 0, refs: [] }; }
  await loadGraph();
  await loadCheck();
  if (state.tab === 'refs') renderRefs();
  if (state.tab === 'wiki') await loadWiki(); else state.pages = null;
  if (state.tab === 'gc') await loadGC();
  if (state.tab === 'search') searchNotice();
  if (state.tab === 'health' && state.verifyFingerprint !== null && state.verifyFingerprint !== (state.stats && state.stats.fingerprint)) {
    $('h-note').textContent = ' The store changed after this report. Run verify again to see the change.';
  }
}

function firstWindow(s) {
  if (state.stats === null && s && typeof s.memories === 'number') {
    state.window.all = s.memories <= SHOW_ALL_LIMIT;
    $('w-all').checked = state.window.all;
  }
}

let polling = false;
async function poll() {
  if (polling) return;
  polling = true;
  try {
    const s = await state.src.stats();
    firstWindow(s);
    const changed = !state.stats || s.fingerprint !== state.stats.fingerprint;
    state.stats = s;
    setStatus('live · ' + s.memories + ' memories · ' + s.refs + ' refs · checked ' + new Date().toLocaleTimeString());
    if (changed) await refreshAll();
  } catch (e) {
    setStatus('the server is not reachable: ' + e.message, true);
  } finally {
    polling = false;
  }
}

function init() {
  const dataEl = document.getElementById('akyuu-data');
  state.src = dataEl ? staticSource(JSON.parse(dataEl.textContent)) : liveSource();
  for (const b of document.querySelectorAll('#tabs button')) b.addEventListener('click', () => switchTab(b.dataset.tab));
  let saved = false;
  try { saved = localStorage.getItem('akyuu-seals') === 'on'; } catch (e) { saved = false; }
  setSeals(saved);
  $('seal-on').addEventListener('change', (e) => {
    setSeals(e.target.checked);
    try { localStorage.setItem('akyuu-seals', e.target.checked ? 'on' : 'off'); } catch (err) { /* the choice lasts until the page closes */ }
  });
  $('f-view').addEventListener('change', (e) => { state.view = e.target.value; loadGraph(); });
  $('m-all').addEventListener('change', (e) => { state.mapAll = e.target.checked; renderGraph(); });
  window.addEventListener('resize', () => { if (state.tab === 'graph' && state.view === 'map') renderGraph(); });
  $('f-kind').addEventListener('change', (e) => { state.filter.kind = e.target.value; renderGraph(); });
  $('f-agent').addEventListener('change', (e) => { state.filter.agent = e.target.value; renderGraph(); });
  $('f-ref').addEventListener('change', (e) => { state.filter.ref = e.target.value; renderGraph(); });
  $('f-layout').addEventListener('change', (e) => { state.compact = e.target.value === 'compact'; fitCanvas($('graph-canvas')); fitCanvas($('gc-canvas')); redrawCurrent(); });
  const num = (id, lo, hi, d) => { const n = Math.round(Number($(id).value)); return isNaN(n) ? d : Math.min(hi, Math.max(lo, n)); };
  $('w-hops').addEventListener('change', () => { state.window.hops = num('w-hops', 0, 10, 2); loadGraph(); });
  $('w-limit').addEventListener('change', () => { state.window.limit = num('w-limit', 1, 100000, 200); loadGraph(); });
  $('w-all').addEventListener('change', (e) => { state.window.all = e.target.checked; loadGraph(); });
  $('search-form').addEventListener('submit', runSearch);
  $('s-show').addEventListener('click', () => {
    const first = state.lastSearch && state.lastSearch.matches[0];
    state.view = 'history';
    $('f-view').value = 'history';
    switchTab('graph');
    if (first && !(state.graph && state.graph.nodes.some(n => n.id === first.id))) { state.window.focus = first.id; loadGraph(); }
    else if (first) renderGraph(first.id);
  });
  $('h-run').addEventListener('click', loadHealth);
  $('c-run').addEventListener('click', loadCheck);
  $('c-kind').addEventListener('change', (e) => { state.checkFilter.kind = e.target.value; renderCheck(); });
  $('c-level').addEventListener('change', (e) => { state.checkFilter.level = e.target.value; renderCheck(); });
  bindZoom($('graph-canvas'));
  bindZoom($('gc-canvas'));
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') closePanel(); });
  // The graph labels are fitted by measure: draw again once the fonts are in.
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(redrawCurrent);
  $('wiki-filter').addEventListener('input', renderWikiNav);
  window.addEventListener('hashchange', openWikiFromHash);
  const start = (location.hash || '#wiki').slice(1);
  if (start.indexOf('wiki/') === 0) state.wikiPage = safeDecodeHash(start.slice(5));
  const first = start.indexOf('wiki/') === 0 ? 'wiki' : TABS.indexOf(start) >= 0 ? start : 'wiki';
  if (state.src.live) {
    poll().then(() => switchTab(first));
    setInterval(poll, 2000);
  } else {
    setStatus('static export, made at ' + fmtTime(state.src.generatedAt));
    state.src.stats().then(s => { firstWindow(s); state.stats = s; }).catch(() => {}).then(refreshAll).then(() => switchTab(first));
  }
}
