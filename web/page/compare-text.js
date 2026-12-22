// ---- compare ---------------------------------------------------------------
// The page does the same comparison as `akyuu compare` (Akyuu.Compare), so
// that a static export can do it too. test/check-page.js runs the same
// cases as test/CompareTests.hs.

// The text in lower case, with white space made one space.
function normText(t) { return t.toLowerCase().split(/\s+/).filter(Boolean).join(' '); }

// The sentences of a text: a sentence ends with . ? or ! before white
// space or the end, or at the end of a line.
function sentences(text) {
  const out = [];
  for (const line of text.split('\n')) {
    let s = line.trim();
    while (s.length) {
      let i = 0;
      for (; i < s.length; i++) {
        if ('.?!'.indexOf(s[i]) >= 0 && (i + 1 === s.length || /\s/.test(s[i + 1]))) { i++; break; }
      }
      out.push(s.slice(0, i));
      s = s.slice(i).replace(/^\s+/, '');
    }
  }
  return out;
}

// The sets of three words in a row. A text of fewer than three words is one item.
function shingles(norm) {
  const w = norm.split(' ').filter(Boolean);
  const out = new Set();
  if (w.length < 3) { out.add(w.join(' ')); return out; }
  for (let i = 0; i + 2 < w.length; i++) out.add(w[i] + ' ' + w[i + 1] + ' ' + w[i + 2]);
  return out;
}

// What two texts share, and the sentences that only one of them has.
function compareText(a, b) {
  const sa = sentences(a), sb = sentences(b);
  const missing = (have, xs) => {
    const known = new Set(have.map(normText));
    const seen = new Set();
    const out = [];
    for (const x of xs) if (!known.has(normText(x)) && !seen.has(x)) { seen.add(x); out.push(x); }
    return out;
  };
  const A = shingles(normText(a)), B = shingles(normText(b));
  let common = 0;
  for (const x of A) if (B.has(x)) common++;
  const union = A.size + B.size - common;
  const onlyA = missing(sb, sa), onlyB = missing(sa, sb);
  return { shared: union === 0 ? 0 : common / union, onlyA: onlyA, onlyB: onlyB, canDropA: onlyA.length === 0, canDropB: onlyB.length === 0 };
}
