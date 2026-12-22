// ---- wiki: Markdown and links, as data --------------------------------
// A memory body is untrusted text. These functions turn it into plain data
// (blocks and inline tokens); the page builds DOM nodes from the data with
// textContent only. Only a small part of Markdown is read: headings, lists
// (two levels), fenced code, quotes, rules, paragraphs, `code`, **strong**,
// *em*, [text](http...) links, bare http(s) URLs, ref names and ids.

function escapeRe(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }

// A matcher for the names of refs in text. A name counts only as a whole
// word: the characters around it are not part of a name.
function refMatcher(names) {
  const list = (names || []).filter(n => typeof n === 'string' && n.length).slice().sort((a, b) => b.length - a.length);
  if (!list.length) return null;
  return new RegExp('(^|[^a-z0-9/_.\\-])(' + list.map(escapeRe).join('|') + ')(?![a-z0-9/_\\-]|\\.[a-z0-9])', 'g');
}

// Inline tokens of one line of text: {t:'text'|'code'|'strong'|'em'|'link'|'url'|'ref'|'id', ...}.
function mdInline(text, namesOrMatcher) {
  const out = [];
  const push = (tok) => {
    if (tok.t === 'text' && out.length && out[out.length - 1].t === 'text') out[out.length - 1].v += tok.v;
    else if (tok.t !== 'text' || tok.v) out.push(tok);
  };
  const matcher = namesOrMatcher instanceof RegExp ? namesOrMatcher : refMatcher(namesOrMatcher);
  // Plain text: find ids, URLs and ref names in it.
  function plain(s) {
    const re = /(sha256-[0-9a-f]{12,64})|(https?:\/\/[^\s<>()]+[^\s<>().,;:!?'"])/g;
    let last = 0, m;
    while ((m = re.exec(s))) {
      refs(s.slice(last, m.index));
      if (m[1]) push({ t: 'id', id: m[1] });
      else push({ t: 'url', href: m[2], v: m[2] });
      last = m.index + m[0].length;
    }
    refs(s.slice(last));
  }
  function refs(s) {
    if (!matcher || !s) { push({ t: 'text', v: s }); return; }
    matcher.lastIndex = 0;
    let last = 0, m;
    while ((m = matcher.exec(s))) {
      const start = m.index + m[1].length;
      push({ t: 'text', v: s.slice(last, start) });
      push({ t: 'ref', name: m[2], v: m[2] });
      last = start + m[2].length;
      matcher.lastIndex = last;
    }
    push({ t: 'text', v: s.slice(last) });
  }
  let i = 0, buf = '';
  const flush = () => { if (buf) { plain(buf); buf = ''; } };
  while (i < text.length) {
    const c = text[i];
    if (c === '`') {
      const j = text.indexOf('`', i + 1);
      if (j > i) { flush(); push({ t: 'code', v: text.slice(i + 1, j) }); i = j + 1; continue; }
    }
    if (c === '*' && text[i + 1] === '*') {
      const j = text.indexOf('**', i + 2);
      if (j > i + 2) { flush(); out.push({ t: 'strong', c: mdInline(text.slice(i + 2, j), matcher) }); i = j + 2; continue; }
    }
    if (c === '*' && text[i + 1] !== ' ' && text[i + 1] !== '*') {
      const j = text.indexOf('*', i + 1);
      if (j > i + 1 && text[j - 1] !== ' ') { flush(); out.push({ t: 'em', c: mdInline(text.slice(i + 1, j), matcher) }); i = j + 1; continue; }
    }
    if (c === '[') {
      const m = /^\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)/.exec(text.slice(i));
      if (m) { flush(); push({ t: 'link', href: m[2], v: m[1] }); i += m[0].length; continue; }
    }
    buf += c; i++;
  }
  flush();
  return out;
}

// Blocks of a body: {t:'h', level, c}, {t:'p', c}, {t:'list', ordered, items:[{c, sub:[...]}]},
// {t:'code', v}, {t:'quote', c}, {t:'hr'}. c is a list of inline tokens.
function mdBlocks(body, names) {
  const matcher = refMatcher(names);
  const lines = String(body || '').replace(/\r/g, '').split('\n');
  const blocks = [];
  let para = [];
  const endPara = () => { if (para.length) { blocks.push({ t: 'p', c: mdInline(para.join(' '), matcher) }); para = []; } };
  const item = /^(\s*)([-*+]|\d+[.)])\s+(.*)$/;
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    const t = line.trim();
    if (/^```/.test(t)) {
      endPara();
      const code = [];
      i++;
      while (i < lines.length && !/^```/.test(lines[i].trim())) code.push(lines[i++]);
      i++;
      blocks.push({ t: 'code', v: code.join('\n') });
      continue;
    }
    if (!t) { endPara(); i++; continue; }
    let m = /^(#{1,4})\s+(.*)$/.exec(t);
    if (m) { endPara(); blocks.push({ t: 'h', level: m[1].length, c: mdInline(m[2], matcher) }); i++; continue; }
    if (/^([-*_])(\s*\1){2,}$/.test(t)) { endPara(); blocks.push({ t: 'hr' }); i++; continue; }
    if (/^>\s?/.test(t)) {
      endPara();
      const q = [];
      while (i < lines.length && /^>\s?/.test(lines[i].trim())) q.push(lines[i++].trim().replace(/^>\s?/, ''));
      blocks.push({ t: 'quote', c: mdInline(q.join(' '), matcher) });
      continue;
    }
    m = item.exec(line);
    if (m) {
      endPara();
      const ordered = /\d/.test(m[2]);
      const base = m[1].length;
      const items = [];
      while (i < lines.length) {
        const mm = item.exec(lines[i]);
        if (mm && mm[1].length <= base) {
          items.push({ c: mdInline(mm[3], matcher), sub: [] });
          i++;
        } else if (mm && mm[1].length > base && items.length) {
          items[items.length - 1].sub.push(mdInline(mm[3], matcher));
          i++;
        } else if (lines[i].trim() && /^\s+\S/.test(lines[i]) && items.length) {
          // A continuation line of the item before.
          const last = items[items.length - 1];
          if (last.sub.length) last.sub[last.sub.length - 1] = last.sub[last.sub.length - 1].concat([{ t: 'text', v: ' ' }], mdInline(lines[i].trim(), matcher));
          else last.c = last.c.concat([{ t: 'text', v: ' ' }], mdInline(lines[i].trim(), matcher));
          i++;
        } else break;
      }
      blocks.push({ t: 'list', ordered: ordered, items: items });
      continue;
    }
    para.push(t);
    i++;
  }
  endPara();
  return blocks;
}

// The refs as a tree by their parts: {name, path, page, children: [...]}, sorted.
function wikiTree(names) {
  const root = { name: '', path: '', page: false, children: [] };
  for (const n of (names || []).slice().sort()) {
    let node = root;
    const parts = n.split('/');
    parts.forEach((p, k) => {
      const path = parts.slice(0, k + 1).join('/');
      let ch = node.children.find(c => c.name === p);
      if (!ch) { ch = { name: p, path: path, page: false, children: [] }; node.children.push(ch); }
      if (k === parts.length - 1) ch.page = true;
      node = ch;
    });
  }
  return root;
}

// The pages whose body names this ref, sorted. A page does not link itself.
function textBacklinks(pages, name) {
  const m = refMatcher([name]);
  if (!m) return [];
  return (pages || []).filter(p => p.name !== name && typeof p.body === 'string' && (m.lastIndex = 0, m.test(p.body))).map(p => p.name).sort();
}

// Is this page a log? Its name has a log part, or its memory is an
// episode or a note (the kinds that append and note write).
function previousEpisode(edges) {
  const outs = (kind) => edges.filter(e => e.dir === 'out' && e.kind === kind).map(e => e.id).sort();
  const f = outs('follows');
  if (f.length) return f[0];
  const d = outs('derived-from');
  return d.length === 1 ? d[0] : null;
}

function isLogPage(name, kind) {
  if (/(^|\/)(log|logs|episodes)(\/|$)/.test(name || '')) return true;
  return kind === 'episode' || kind === 'note';
}
