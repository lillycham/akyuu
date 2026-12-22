// ---- tabs, polling, start ------------------------------------------------------------

const TABS = ['wiki', 'graph', 'refs', 'search', 'gc', 'check', 'health'];

// How each tab gets its data and shows it.
const SHOW = { wiki: loadWiki, graph: loadGraph, refs: loadRefs, search: searchNotice, gc: loadGC, check: loadCheck, health: showHealth };

// Before the first answer about the store there is nothing to show yet: then the
// tab only becomes the current one, and `poll` shows it.
async function showTab(scrollTo) { if (state.ready) await SHOW[state.tab](scrollTo); }

function switchTab(tab, scrollTo) {
  state.tab = tab;
  for (const b of document.querySelectorAll('#tabs button')) b.setAttribute('aria-selected', String(b.dataset.tab === tab));
  for (const v of document.querySelectorAll('.view')) v.hidden = v.id !== 'view-' + tab;
  if (tab === 'wiki') {
    if (state.wikiPage && location.hash !== '#wiki/' + state.wikiPage) history.replaceState(null, '', '#wiki/' + state.wikiPage);
  } else if (location.hash !== '#' + tab) history.replaceState(null, '', '#' + tab);
  return showTab(scrollTo);
}

function redrawCurrent() {
  if (state.tab === 'graph') renderGraph();
  else if (state.tab === 'gc') renderGC();
}

// The first facts about the store: choose the window of the graph for its size.
function begin(s) {
  if (s && typeof s.memories === 'number') {
    state.window.all = s.memories <= SHOW_ALL_LIMIT;
    $('w-all').checked = state.window.all;
  }
  state.stats = s;
  state.ready = true;
}

let polling = false;
async function poll() {
  // Nobody looks at a hidden page. It catches up when it is shown again.
  if (polling || document.hidden) return;
  polling = true;
  try {
    const s = await state.src.stats();
    const first = !state.ready;
    const changed = first || s.fingerprint !== state.stats.fingerprint;
    if (first) begin(s);
    else {
      state.stats = s;
      if (changed) forgetParts();
    }
    setStatus('live · ' + s.memories + ' memories · ' + s.refs + ' refs · checked ' + new Date().toLocaleTimeString());
    if (changed) await showTab();
    if (checkIsDue()) await loadCheck();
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
    const hits = state.lastSearch ? state.lastSearch.matches : [];
    state.view = 'history';
    $('f-view').value = 'history';
    // Go to the best hit. If the window does not have it, start from it.
    const best = hits.length ? hits[0].id : null;
    if (best && !state.window.all && !(state.graph && state.graph.nodes.some(n => n.id === best))) state.window.focus = best;
    switchTab('graph', best);
  });
  $('h-run').addEventListener('click', loadHealth);
  $('c-run').addEventListener('click', () => { parts.delete('check'); loadCheck(); });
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
  switchTab(start.indexOf('wiki/') === 0 ? 'wiki' : TABS.indexOf(start) >= 0 ? start : 'wiki');
  if (state.src.live) {
    poll();
    setInterval(poll, 2000);
    document.addEventListener('visibilitychange', poll);
  } else {
    setStatus('static export, made at ' + fmtTime(state.src.generatedAt));
    state.src.stats().catch(() => null).then(begin).then(() => showTab()).then(loadCheck);
  }
}
