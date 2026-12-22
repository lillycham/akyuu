// ---- check -----------------------------------------------------------------------

const LEVELS = ['problem', 'suggestion', 'info'];
const LEVEL_TITLE = { problem: 'Problem', suggestion: 'Suggestion', info: 'Information' };

// Fetch the report of the check and show the count on the tab. The check
// reads every body, and the server does nothing else meanwhile. So when its tab
// is not open, the count waits for the other data, and it is renewed at most
// once in CHECK_EVERY milliseconds (`checkIsDue`).
const CHECK_EVERY = 30000;
let checkedTurn = -1, checkedAt = 0;

function checkIsDue() { return checkedTurn !== storeTurn && Date.now() - checkedAt >= CHECK_EVERY; }

async function loadCheck() {
  const turn = storeTurn;
  let report = null, error = null;
  try { report = await part('check'); } catch (e) { error = e.message; }
  if (turn !== storeTurn) return;
  checkedTurn = turn;
  checkedAt = Date.now();
  state.check = report;
  state.checkError = error;
  const badge = $('check-badge');
  const problems = state.check ? state.check.findings.filter(f => f.severity === 'problem').length : 0;
  badge.textContent = String(problems);
  badge.hidden = problems === 0;
  renderCheck();
}

function renderCheck() {
  const box = $('check-list');
  const summary = $('c-summary');
  box.replaceChildren();
  summary.replaceChildren();
  if (!state.check) {
    summary.textContent = state.checkError || 'No report yet.';
    return;
  }
  const c = state.check;
  const names = c.refs || {};
  const kinds = Array.from(new Set(c.findings.map(f => f.kind))).sort();
  fillSelect($('c-kind'), kinds, state.checkFilter.kind);
  fillSelect($('c-level'), LEVELS, state.checkFilter.level);
  const bySev = (sev) => c.findings.filter(f => f.severity === sev).length;
  if (!c.findings.length) {
    summary.appendChild(el('span', { class: 'pill good', text: 'all clear' }));
    summary.appendChild(document.createTextNode(' Nothing needs attention. The check looks for stale links, forks, duplicates and memories that nothing keeps.'));
  } else {
    summary.textContent = count(bySev('problem'), 'problem', 'problems') + ', ' + count(bySev('suggestion'), 'suggestion', 'suggestions') + ', ' + count(bySev('info'), 'note', 'notes') + '.';
  }
  $('c-note').textContent = state.src.live ? ' The check reads the store and changes nothing.' : ' From the export.';
  const shown = c.findings.filter(f => (!state.checkFilter.kind || f.kind === state.checkFilter.kind) &&
    (!state.checkFilter.level || f.severity === state.checkFilter.level));
  if (c.findings.length && !shown.length) {
    box.appendChild(el('p', { class: 'pad muted', text: 'No finding matches the filter.' }));
    return;
  }
  const withName = (id) => el('span', {}, [idLink(id), names[id] ? el('span', { class: 'muted', text: ' ' + names[id].join(', ') }) : '']);
  for (const sev of LEVELS) {
    for (const f of shown.filter(x => x.severity === sev)) {
      const card = el('div', { class: 'card finding sev-' + sev }, [
        el('h3', {}, [el('span', { class: 'pill ' + (sev === 'problem' ? 'bad' : sev === 'suggestion' ? 'now' : ''), text: LEVEL_TITLE[sev] }), el('span', { class: 'pill', text: f.kind })]),
        el('p', { class: 'why', text: f.why }),
        el('div', { class: 'ids' }, f.ids.map(withName))]);
      if (f.related.length) card.appendChild(el('div', { class: 'ids' }, [el('span', { class: 'muted', text: 'read instead:' })].concat(f.related.map(withName))));
      // A pair can be compared: both memories, and what only one of them says.
      const pair = f.kind === 'fork' ? f.related : f.ids;
      if ((f.kind === 'near-duplicate' || f.kind === 'duplicate-body' || f.kind === 'fork') && pair.length >= 2) {
        card.appendChild(el('p', {}, [el('button', { type: 'button', text: 'Compare', onclick: () => showCompare(pair[0], pair[1]) })]));
      }
      box.appendChild(card);
    }
  }
}

// The side panel for two memories: who they are, how much they share, and the
// sentences that only one of them has. A memory that has a sentence the other
// lacks cannot be dropped in favour of the other.
async function showCompare(a, b) {
  const seq = ++panelSeq;
  const p = panel();
  panelHeader(p, 'Compare ' + shortId(a) + ' and ' + shortId(b));
  p.appendChild(el('p', { class: 'muted', text: 'loading' }));
  let ma, mb;
  try { [ma, mb] = await Promise.all([state.src.memory(a), state.src.memory(b)]); }
  catch (e) {
    if (seq !== panelSeq) return;
    const q = panel();
    panelHeader(q, 'Cannot compare');
    q.appendChild(el('p', { text: e.message }));
    return;
  }
  if (seq !== panelSeq) return;
  const c = compareText(ma.body, mb.body);
  const q = panel();
  panelHeader(q, 'Compare ' + shortId(a) + ' and ' + shortId(b));
  const refsOf = (m) => (m.refs || []).filter(r => !r.generation).map(r => r.name);
  const who = (tag, id, m) => el('p', {}, [el('strong', { text: tag + ' ' }), idLink(id),
    el('span', { class: 'muted', text: ' ' + m.kind + ' · ' + m.agent + ' · ' + fmtTime(m.created) + (refsOf(m).length ? ' · ' + refsOf(m).join(', ') : '') })]);
  q.appendChild(who('A', a, ma));
  q.appendChild(who('B', b, mb));
  q.appendChild(el('p', { text: 'They share ' + Math.round(c.shared * 100) + '% of their text (word triples).' }));
  const only = (tag, xs) => {
    q.appendChild(el('h2', { text: 'Only in ' + tag + ' (' + xs.length + ')' }));
    if (!xs.length) q.appendChild(el('p', { class: 'muted', text: 'Nothing: all of its text is in the other memory.' }));
    const ul = el('ul', { class: 'plain' });
    for (const x of xs) ul.appendChild(el('li', { text: x }));
    q.appendChild(ul);
  };
  only('A', c.onlyA);
  only('B', c.onlyB);
  const drop = (from, to, ok) => el('p', {}, [el('span', { class: 'pill ' + (ok ? 'good' : 'bad'), text: ok ? 'can be dropped' : 'cannot be dropped' }),
    ' ' + from + ' ' + (ok ? 'says nothing that ' + to + ' lacks.' : 'has text that ' + to + ' lacks. Merge it or keep both.')]);
  q.appendChild(drop('A', 'B', c.canDropA));
  q.appendChild(drop('B', 'A', c.canDropB));
}
