// Draws highlights. Positions arrive in screen pixels and are scaled to this monitor.
const add = (cls, style, text) => {
  const e = document.createElement('div');
  e.className = cls;
  for (const [k, v] of Object.entries(style)) e.style[k] = typeof v === 'number' ? v + 'px' : v;
  if (text != null) e.textContent = text;
  document.body.append(e);
  return e;
};
const caption = (text, x, y) => {
  if (!text) return;
  const e = add('text', { left: x, top: y }, text);
  const r = e.getBoundingClientRect();
  e.style.left = Math.max(6, Math.min(x, innerWidth - r.width - 6)) + 'px';
  e.style.top = Math.max(6, Math.min(y, innerHeight - r.height - 6)) + 'px';
};
let latest = null;
function draw() {
  document.querySelectorAll('body > div').forEach(e => e.remove());
  if (!latest) return;
  const k = 1 / devicePixelRatio;
  for (const m of latest.items) {
    const [x, y, w, h] = [m.x * k, m.y * k, m.w * k, m.h * k];
    if (m.kind === 'badge') add('badge', { left: Math.max(0, x - 5), top: Math.max(0, y - 7) }, m.text);
    else if (m.kind === 'ring') add('ring', { left: x, top: y });
    else if (m.kind === 'pin') add('text pin', { left: x, top: y }, m.text);
    else if (m.kind === 'label') caption(m.text, x, y);
    else if (m.kind === 'line') { add('line', { left: x, top: y, width: Math.hypot(w, h), transform: `rotate(${Math.atan2(h, w)}rad)` }); caption(m.text, x + w + 8, y + h + 8); }
    else { add(m.kind, { left: x - 4, top: y - 4, width: w + 8, height: h + 8 }); caption(m.text, x, y + h + 10); }
  }
}

// The companion: glides to where Blueski is about to act. Its colour says what is happening.
const halo = document.getElementById('halo'), tag = halo.querySelector('b');
let at = null;
function fly() {
  halo.hidden = !at;
  if (!at) return;
  const k = 1 / devicePixelRatio, [x, y] = [at.x * k, at.y * k];
  halo.className = at.mood;
  halo.style.transform = `translate(${x}px, ${y}px)`;
  tag.textContent = at.label;
  tag.hidden = !at.label;
  // Near the right edge the words go on the other side.
  halo.classList.toggle('left', x + 40 + tag.offsetWidth > innerWidth);
}
window.__TAURI__.event.listen('halo', e => {
  // It appears in place, and only glides once it is already on screen.
  if (!at && e.payload) { halo.style.transition = 'none'; at = e.payload; fly(); halo.offsetWidth; halo.style.transition = ''; return; }
  at = e.payload; fly();
});
window.__TAURI__.event.listen('marks', e => { latest = e.payload; draw(); });
// The overlay may land on a monitor with another scale just after it is shown.
addEventListener('resize', () => { draw(); fly(); });
