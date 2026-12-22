// ---------------------------------------------------------------------
// The page. Data from the store goes into the DOM only as text
// (textContent, setAttribute), never as HTML: a memory body is untrusted.
// ---------------------------------------------------------------------

const SVGNS = 'http://www.w3.org/2000/svg';
const GC_ALL_LIMIT = 2000;
// A store up to this size starts with the whole graph. A bigger one starts
// with the window of the server: the newest heads and two hops.
const SHOW_ALL_LIMIT = 1000;

function el(tag, attrs, children) {
  const e = document.createElement(tag);
  for (const k in attrs || {}) {
    if (k === 'text') e.textContent = attrs[k];
    else if (k === 'onclick') e.addEventListener('click', attrs[k]);
    else if (k === 'class') e.className = attrs[k];
    else e.setAttribute(k, attrs[k]);
  }
  for (const c of children || []) if (c != null) e.appendChild(typeof c === 'string' ? document.createTextNode(c) : c);
  return e;
}
function svg(tag, attrs, children) {
  const e = document.createElementNS(SVGNS, tag);
  for (const k in attrs || {}) {
    if (k === 'text') e.textContent = attrs[k];
    else e.setAttribute(k, attrs[k]);
  }
  for (const c of children || []) if (c != null) e.appendChild(c);
  return e;
}
function fmtTime(t) {
  if (!t) return '';
  const d = new Date(t);
  return isNaN(d) ? String(t) : d.toISOString().replace('T', ' ').replace(/\.\d+Z$/, 'Z');
}
// A text cut to at most n characters, as nodes: the ellipsis of a cut text
// is in its own span, set in mono. (The ellipsis of the Mincho face is the
// Japanese one, centred on the line.)
function clip(t, n) { return t.length > n ? [t.slice(0, n - 1).trimEnd(), el('span', { class: 'ell', text: '…' })] : [t]; }
function count(n, one, many) { return n + ' ' + (n === 1 ? one : many); }
// The hue of a kind, from teal to violet, to sit in the indigo palette. The
// stylesheet makes the colours from it, so they follow the theme.
function kindStyle(kind) { return '--kh: ' + (150 + kindHue(kind) % 160); }

// The width of a text in a CSS font, measured on a canvas. Without a canvas
// (the check in node) it is about 0.6em a character.
let measure;
function textWidth(text, font, size) {
  if (measure === undefined) {
    const c = document.createElement('canvas');
    measure = c && c.getContext ? c.getContext('2d') : null;
  }
  if (!measure) return text.length * size * 0.6;
  measure.font = font;
  return measure.measureText(text).width;
}
function fontVar(name, fallback) {
  const v = typeof getComputedStyle === 'function' ? getComputedStyle(document.documentElement).getPropertyValue(name).trim() : '';
  return v || fallback;
}
// The text of an SVG label that fits in max pixels: the longest start of
// the text that fits with an ellipsis, as tspans. The ellipsis is in mono.
function fitLabel(text, weight, size, family, max, fontCache) {
  const fam = (fontCache && fontCache[family]) || fontVar(family, 'monospace');
  const monoFam = (fontCache && fontCache['--font-mono']) || fontVar('--font-mono', 'monospace');
  const font = weight + ' ' + size + 'px ' + fam;
  if (textWidth(text, font, size) <= max) return [svg('tspan', { text: text })];
  const room = max - textWidth('…', '400 ' + size + 'px ' + monoFam, size);
  let lo = 0, hi = text.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (textWidth(text.slice(0, mid).trimEnd(), font, size) <= room) lo = mid; else hi = mid - 1;
  }
  return [svg('tspan', { text: text.slice(0, lo).trimEnd() }), svg('tspan', { class: 'ell', text: '…' })];
}
function idLink(id, label) {
  return el('span', { class: 'link mono', text: label || shortId(id), title: id, onclick: () => selectNode(id) });
}
