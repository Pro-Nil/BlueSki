const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const $ = id => document.getElementById(id);
const MODES = { drive: 'Drive', background: 'Background', guide: 'Guide', 'dry-run': 'Dry-run' };
let s = {}, offer = false;
const act = (action, text = '') => invoke('from_tray', { action, text });

$('t-modes').append(...Object.entries(MODES).map(([id, name]) => {
  const b = document.createElement('button');
  Object.assign(b, { textContent: name, onclick: () => invoke('set_mode', { mode: id }) });
  b.dataset.mode = id;
  return b;
}));
function draw(next) {
  s = next;
  $('t-sub').textContent = [s.brain, s.app].filter(Boolean).join(' · ');
  $('t-status').textContent = s.busy ? s.note || s.status : s.status || 'Ready';
  $('t-stop').hidden = !(s.busy || s.listening || s.live);
  $('t-private').checked = !!s.private;
  document.querySelectorAll('[data-mode]').forEach(b => b.setAttribute('aria-selected', b.dataset.mode === s.mode));
}
$('t-ask').onsubmit = e => { e.preventDefault(); const t = $('t-text').value.trim(); if (t) { $('t-text').value = ''; act('run', t); } };
$('t-mic').onclick = () => act('mic');
$('t-stop').onclick = () => invoke('stop');
$('t-companion').onchange = e => invoke('toggle', { name: 'companion', on: e.target.checked });
$('t-private').onchange = e => invoke('toggle', { name: 'private', on: e.target.checked });
document.querySelectorAll('[data-do]').forEach(b => { b.onclick = () => act(b.dataset.do); });
$('t-quit').onclick = () => invoke('quit');
$('t-update').onclick = async () => {
  if (offer) return invoke('open_update').catch(e => { $('t-status').textContent = e; });
  $('t-status').textContent = 'Checking…';
  try {
    const m = await invoke('check_update');
    offer = !!m;
    $('t-status').textContent = m ? `Version ${m.version} is ready.` : 'Blueski is up to date.';
    if (m) $('t-update').textContent = `Open release ${m.version}`;
  } catch (e) { $('t-status').textContent = e; }
};
addEventListener('keydown', e => { if (e.key === 'Escape') act(''); });
addEventListener('contextmenu', e => e.preventDefault());
listen('state', e => draw(e.payload));
async function fresh() {
  const [state, info] = [await invoke('state'), await invoke('get_settings')];
  $('t-title').textContent = `Blueski ${info.version}`;
  $('t-companion').checked = info.settings.companion;
  draw(state);
  $('t-text').focus();
}
listen('tray-open', fresh);
fresh();
