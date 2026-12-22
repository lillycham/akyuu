// ---- wiki ---------------------------------------------------------------
// The refs as pages. The body is Markdown, built as DOM nodes from the data
// of mdBlocks: no HTML from the store reaches the page.

function pageNames() { return (state.pages || []).filter(p => !p.error).map(p => p.name); }
function pageOf(name) { return (state.pages || []).find(p => p.name === name) || null; }
function holderOf(id) {
  const p = (state.pages || []).find(x => x.id === id);
  return p ? p.name : null;
}

function inlineNodes(tokens) {
  const out = [];
  for (const k of tokens) {
    if (k.t === 'text') out.push(document.createTextNode(k.v));
    else if (k.t === 'code') out.push(el('code', { text: k.v }));
    else if (k.t === 'strong') out.push(el('strong', {}, inlineNodes(k.c)));
    else if (k.t === 'em') out.push(el('em', {}, inlineNodes(k.c)));
    else if (k.t === 'ref') out.push(el('a', { class: 'link', href: '#wiki/' + k.name, text: k.v }));
    else if (k.t === 'id') {
      const full = k.id.length === 71 ? k.id : null;
      out.push(full ? idLink(full, shortId(full)) : el('span', { class: 'mono', text: k.id }));
    } else if (k.t === 'link' || k.t === 'url') {
      out.push(el('a', { href: k.href, text: k.v, target: '_blank', rel: 'noopener noreferrer' }));
    }
  }
  return out;
}

function blockNodes(blocks) {
  const out = [];
  for (const b of blocks) {
    if (b.t === 'h') out.push(el('h' + Math.min(6, b.level + 1), {}, inlineNodes(b.c)));
    else if (b.t === 'p') out.push(el('p', {}, inlineNodes(b.c)));
    else if (b.t === 'code') out.push(el('pre', { class: 'body', text: b.v }));
    else if (b.t === 'quote') out.push(el('blockquote', {}, inlineNodes(b.c)));
    else if (b.t === 'hr') out.push(el('hr'));
    else if (b.t === 'list') {
      const l = el(b.ordered ? 'ol' : 'ul');
      for (const it of b.items) {
        const li = el('li', {}, inlineNodes(it.c));
        if (it.sub.length) li.appendChild(el('ul', {}, it.sub.map(s => el('li', {}, inlineNodes(s)))));
        l.appendChild(li);
      }
      out.push(l);
    }
  }
  return out;
}

async function loadWiki() {
  const turn = storeTurn;
  let r = { pages: [] }, error = null;
  try { r = await part('pages'); } catch (e) { error = e.message; }
  if (turn !== storeTurn || state.tab !== 'wiki') return;
  const changed = state.pages !== r.pages;
  state.pages = r.pages;
  state.wikiHome = r.home || null;
  state.pagesError = error;
  pickWikiPage();
  if (changed) renderWikiNav();
  await renderWikiPage();
}

// Without a page, or with one that is gone: the first ref of the tier always
// of the manifest (the server finds it), else the first ref by name.
function pickWikiPage() {
  if (state.wikiPage && pageOf(state.wikiPage)) return;
  const names = pageNames();
  state.wikiPage = (state.wikiHome && names.indexOf(state.wikiHome) >= 0 ? state.wikiHome : names[0]) || null;
}

// All that the page of a topic shows, as one text. While it is the same, a
// change elsewhere in the store must not draw the page again under a reader:
// that closes the older episodes that they opened, and moves the text.
function wikiKey(p, m) {
  // The blocks, because a new topic matters only if the text has its name.
  return JSON.stringify([p, mdBlocks(p.body, pageNames()), m && m.edges, m && m.links, textBacklinks(state.pages, p.name)]);
}

function renderWikiNav() {
  const nav = $('wiki-nav');
  nav.replaceChildren();
  if (state.pagesError) { nav.appendChild(el('p', { class: 'notice warn', text: state.pagesError })); return; }
  const f = ($('wiki-filter').value || '').trim().toLowerCase();
  const names = (state.pages || []).map(p => p.name).filter(n => !f || n.toLowerCase().indexOf(f) >= 0);
  if (!names.length) { nav.appendChild(el('p', { class: 'muted', text: f ? 'No ref matches.' : 'The store has no refs yet.' })); return; }
  function tree(node) {
    const ul = el('ul', { class: 'wtree' });
    for (const c of node.children) {
      const li = el('li');
      if (c.page) {
        const a = el('a', { class: 'link' + (c.path === state.wikiPage ? ' current' : ''), href: '#wiki/' + c.path, text: c.name });
        li.appendChild(a);
      } else li.appendChild(el('span', { class: 'muted', text: c.name + '/' }));
      if (c.children.length) li.appendChild(tree(c));
      ul.appendChild(li);
    }
    return ul;
  }
  nav.appendChild(tree(wikiTree(names)));
}

let wikiSeq = 0;
async function renderWikiPage() {
  const seq = ++wikiSeq;
  const art = $('wiki-page');
  const names = pageNames();
  pickWikiPage();
  const open = state.wikiPage && pageOf(state.wikiPage);
  let m = null;
  if (open && state.wikiShown && state.wikiShown.name === open.name) {
    try { m = await state.src.memory(open.id); } catch (e) { m = null; }
    if (seq !== wikiSeq || state.wikiShown.key === wikiKey(open, m)) return;
  }
  state.wikiShown = null;
  art.replaceChildren();
  if (!state.wikiPage) { art.appendChild(el('p', { class: 'muted', text: 'No pages: add a memory under a ref (akyuu add --ref, or akyuu init).' })); return; }
  const p = pageOf(state.wikiPage);
  const name = p.name;
  if (location.hash !== '#wiki/' + name && state.tab === 'wiki') history.replaceState(null, '', '#wiki/' + name);
  // The title: the path of the ref quiet, its last part inked.
  const cut = name.lastIndexOf('/') + 1;
  art.appendChild(el('h1', {}, [el('span', { class: 'ns', text: name.slice(0, cut) }), el('span', { class: 'leaf', text: name.slice(cut) })]));
  if (p.error) { art.appendChild(el('p', { class: 'notice warn', text: p.error })); return; }
  art.appendChild(el('p', { class: 'muted meta' }, [p.kind + ' · by ' + p.agent + ' · ' + fmtTime(p.created) + ' · ', idLink(p.id)]));
  const body = el('div', { class: 'md' }, blockNodes(mdBlocks(p.body, names)));
  art.appendChild(body);
  // Links and backlinks, from the edges of the memory and from the text.
  const side = el('div', { class: 'wlinks' });
  art.appendChild(side);
  if (!m) {
    try { m = await state.src.memory(p.id); } catch (e) { m = null; }
    if (seq !== wikiSeq) return;
  }
  state.wikiShown = { name: name, key: wikiKey(p, m) };
  const label = (id) => {
    const h = holderOf(id);
    return h ? el('a', { class: 'link', href: '#wiki/' + h, text: h }) : idLink(id);
  };
  if (m) {
    const outs = m.edges.filter(e => e.dir === 'out' && e.kind !== 'supersedes');
    const refOuts = (m.links || []).filter(l => l.dir === 'out');
    if (outs.length || refOuts.length) {
      side.appendChild(el('h2', { text: 'Links to' }));
      side.appendChild(el('ul', { class: 'plain' }, refOuts.map(l => el('li', {}, [el('span', { class: 'muted', text: 'about ' }), el('a', { class: 'link', href: '#wiki/' + l.ref, text: l.ref }),
        l.id ? null : el('span', { class: 'pill bad', text: 'no such ref' })])).concat(
        outs.map(e => el('li', {}, [el('span', { class: 'muted', text: e.kind + ' ' }), label(e.id)])))));
    }
  }
  const ins = m ? m.edges.filter(e => e.dir === 'in' && e.kind !== 'supersedes') : [];
  const refIns = m ? (m.links || []).filter(l => l.dir === 'in') : [];
  const texts = textBacklinks(state.pages, name);
  side.appendChild(el('h2', { text: 'Linked from' }));
  if (!ins.length && !refIns.length && !texts.length) side.appendChild(el('p', { class: 'muted', text: 'Nothing links here.' }));
  else {
    const ul = el('ul', { class: 'plain' });
    for (const l of refIns) ul.appendChild(el('li', {}, [label(l.id), el('span', { class: 'muted', text: ' (about-ref)' })]));
    for (const e of ins) ul.appendChild(el('li', {}, [label(e.id), el('span', { class: 'muted', text: ' (' + e.kind + ')' })]));
    for (const t of texts) ul.appendChild(el('li', {}, [el('a', { class: 'link', href: '#wiki/' + t, text: t }), el('span', { class: 'muted', text: ' (names it)' })]));
    side.appendChild(ul);
  }
  // History: the older values of the ref, with a comparison to now.
  if (p.history && p.history.length) {
    side.appendChild(el('h2', { text: 'History' }));
    const ol = el('ol', { class: 'timeline' });
    ol.appendChild(el('li', {}, [idLink(p.id), el('span', { class: 'muted', text: ' now' })]));
    for (const h of p.history) {
      ol.appendChild(el('li', {}, [idLink(h), ' ', el('button', { type: 'button', text: 'compare with now', onclick: () => showCompare(h, p.id) })]));
    }
    side.appendChild(ol);
  }
  // A log: its episodes, newest first.
  if (isLogPage(name, p.kind)) {
    side.appendChild(el('h2', { text: 'Episodes' }));
    const ol = el('ol', { class: 'timeline episodes' });
    side.appendChild(ol);
    await showEpisodes(ol, seq, p.id, 15, m);
  }
}

// Walk a log from an episode to the one before it, n at a time: its follows
// edge, or in an older log its one derived-from edge (Akyuu.Episode.previous).
// `seq` is the drawing of the page that the list is a part of.
async function showEpisodes(ol, seq, start, n, firstMem) {
  let id = start;
  const names = pageNames();
  for (let k = 0; id && k < n; k++) {
    let m = k === 0 && firstMem && firstMem.id === id ? firstMem : null;
    if (!m) {
      try { m = await state.src.memory(id); } catch (e) { ol.appendChild(el('li', { class: 'notkept' }, [el('span', { class: 'muted', text: 'older episodes are gone (GC) or cannot be read' })])); return; }
    }
    if (seq !== wikiSeq) return;
    ol.appendChild(el('li', {}, [
      el('div', { class: 'muted' }, [fmtTime(m.created) + ' · ' + m.kind + ' · ' + m.agent + ' · ', idLink(m.id)]),
      el('div', { class: 'md' }, blockNodes(mdBlocks(m.body, names)))
    ]));
    id = previousEpisode(m.edges);
  }
  if (id) {
    const more = el('li', {}, [el('button', { type: 'button', text: 'older episodes', onclick: () => { more.remove(); showEpisodes(ol, seq, id, n); } })]);
    ol.appendChild(more);
  }
}

function safeDecodeHash(s) {
  try { return decodeURIComponent(s); } catch (e) { return s; }
}

function openWikiFromHash() {
  const h = location.hash || '';
  if (h.indexOf('#wiki/') === 0) {
    state.wikiPage = safeDecodeHash(h.slice(6));
    if (state.tab !== 'wiki' || !state.ready) switchTab('wiki');
    else { renderWikiNav(); renderWikiPage(); }
    $('view-wiki').scrollTop = 0;
    $('wiki-page').scrollTop = 0;
  }
}
