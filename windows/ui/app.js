const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const $ = id => document.getElementById(id);
const root = $('root');
let labels = '', s = {}, open = false, view = 'main', toast = 0, toastTimer = 0, showToast = false, countdown = 0, wasBusy = false, openedAt = 0, hover = false;

const MODES = {
  drive: ['Drive', 'Uses your mouse and keyboard'],
  background: ['Background', 'Presses controls without moving your mouse'],
  guide: ['Guide', 'Points things out, never clicks'],
  'dry-run': ['Dry-run', 'Shows what it would do, changes nothing'],
};
const NEXT = { drive: 'background', background: 'guide', guide: 'dry-run', 'dry-run': 'drive' };

// The rest of the window lets clicks through, so report exactly what is visible.
function report() {
  const rects = [$('orb'), $('pill'), $('camera'), $('approval'), $('drawer')].filter(e => !e.hidden).map(e => {
    const r = e.getBoundingClientRect();
    return [r.x, r.y, r.width, r.height];
  });
  invoke('set_hits', { rects, scale: devicePixelRatio });
}
new ResizeObserver(report).observe(root);
new MutationObserver(() => requestAnimationFrame(report)).observe(root, { subtree: true, attributes: true, attributeFilter: ['hidden', 'class'], childList: true });
addEventListener('resize', report);

function setOpen(on, focus = true) {
  if (open === on) { if (on && focus) $('text').focus(); return; }
  open = on;
  openedAt = performance.now();
  if (!on) setView('main');
  invoke('drawer', { open: on, focus });
  render();
  if (on && focus) setTimeout(() => $('text').focus(), 60);
}
function setView(v) {
  view = v;
  for (const n of ['main', 'help', 'settings', 'setup']) $('view-' + n).hidden = n !== v;
  $('b-settings').setAttribute('aria-pressed', v === 'settings');
  $('b-help').setAttribute('aria-pressed', v === 'help');
  if (v === 'settings') Settings.load();
  if (v === 'setup') Setup.start();
}

function pillText() {
  if (s.listening && !s.busy) return s.heard || 'Listening…';
  if (s.transcribing) return s.heard || 'Writing that down…';
  if (s.live) {
    if (!s.liveReady) return 'Connecting live voice…';
    if (s.busy) return s.note || 'Working…';
    return s.said || s.heard || 'Live voice is on. Just talk.';
  }
  if (s.busy) return s.note || s.status || 'Working…';
  if (s.download != null) return `Downloading the speech model… ${s.download}%`;
  if (s.paused) return 'Paused · say “continue”';
  if (showToast) return s.status;
  if (hover) return 'Click to open Blueski';
  return '';
}

function render() {
  root.className = [open && 'open', s.listening || (s.live && !s.busy) ? 'listening' : s.approval || s.paused ? 'attention' : s.thinking || s.transcribing ? 'thinking' : s.busy ? 'acting' : ''].filter(Boolean).join(' ');
  const a = s.approval;
  $('approval').hidden = !a;
  const cam = !!s.camera || !!s.task;
  $('drawer').hidden = !open || !!a || cam;
  $('ap-voice').hidden = !s.handsFree || !!a?.agent;
  const text = pillText();
  const stop = s.busy || s.listening || s.live;
  $('pill').hidden = (open && !a) || !text || !!a || cam;
  $('pill-text').textContent = text;
  $('pill-stop').hidden = !stop;
  $('pill-resume').hidden = $('pill-drop').hidden = !s.paused || stop;
  $('pill').classList.toggle('has-button', stop || !!s.paused);
  $('bars').hidden = !(s.listening || s.live);

  $('app-name').textContent = s.app ? (s.host ? `${s.app} · ${s.host}` : s.app) : 'No window yet';
  $('app-dot').classList.toggle('on', !!s.app);
  $('status').textContent = s.listening ? 'Listening…' : s.transcribing ? 'Writing that down…' : s.busy && s.step ? `Step ${s.step} · ${s.note || s.status}` : s.status || '';
  $('status').classList.toggle('attention', !!s.attention);
  $('badge').hidden = !s.badge || s.busy;
  $('badge').textContent = { executed: 'Done', verified: 'Checked', attention: 'Needs a look' }[s.badge] || '';
  $('badge').title = { executed: 'The steps ran. The result was not checked separately', verified: 'The result was checked on screen' }[s.badge] || '';
  $('badge').className = `badge ${s.badge}`;
  $('answer-box').hidden = !s.answer;
  $('paused').hidden = !s.paused || !!s.busy;
  const names = s.busy ? [] : s.controls || [];
  $('controls').hidden = !names.length;
  if (names.join('\n') !== labels) {
    labels = names.join('\n');
    $('control-list').replaceChildren(...names.map((name, i) => {
      const b = document.createElement('button'), n = document.createElement('b');
      n.textContent = i + 1;
      b.append(n, name || 'Unnamed');
      b.onclick = () => run(`click ${i + 1}`);
      return b;
    }));
  }
  if ($('answer').textContent !== s.answer) $('answer').textContent = s.answer || '';
  $('talk').hidden = !s.live;
  $('live-heard').textContent = s.heard || '';
  $('live-said').textContent = s.said || (s.liveReady ? 'Just talk.' : 'Connecting…');
  $('b-live').classList.toggle('on', !!s.live);
  $('b-live').querySelector('span').textContent = s.live ? 'End live' : 'Live';
  $('chips').hidden = !!names.length;
  $('b-sum').querySelector('span').textContent = s.ready === false ? 'Read' : 'Summarize';
  const halt = s.busy || s.listening;
  $('b-mic').classList.toggle('stop', !!halt);
  $('b-mic').querySelector('use').setAttribute('href', halt ? '#i-stop' : '#i-mic');
  $('b-mic').setAttribute('aria-label', halt ? 'Stop' : 'Talk');
  $('b-mic').title = halt ? 'Stop' : 'Talk';

  $('brain-name').textContent = s.brain || '';
  const mode = MODES[s.mode] || MODES.drive;
  $('mode-name').textContent = mode[0];
  $('b-mode').title = `${mode[1]}. Click to change`;
  $('safe-name').textContent = s.ask ? 'Ask' : 'Auto';
  $('b-safe').className = 'flat ' + (s.ask ? '' : 'warm');
  $('b-safe').querySelector('use').setAttribute('href', s.ask ? '#i-hand' : '#i-bolt');
  $('b-safe').title = s.ask ? 'Asks before every step. Click for Auto' : 'Asks only before risky steps. Click to be asked every time';
  $('b-free').classList.toggle('hot', !!s.unleashed);
  $('b-free').title = s.unleashed ? 'Unleashed: no confirmations and no limits. Click to turn it off' : 'Unleash: no confirmations and no limits';
  $('vision-name').textContent = s.excluded ? 'Excluded' : 'Vision';
  $('b-vision').classList.toggle('on', !!s.vision && !s.excluded);
  $('b-vision').title = `${s.vision ? 'The brain can see the window' : 'The brain reads names only'}. Right-click to ${s.excluded ? 'let Blueski look at' : 'leave out'} ${s.app || 'this app'}`;
  $('b-private').classList.toggle('on', !!s.private);
  $('b-private').title = s.private ? 'Private Session is on: nothing is remembered' : 'Private Session: remember nothing';
  $('b-speak').classList.toggle('on', !!s.speak);
  $('b-speak').title = s.speak ? 'Answers are read aloud' : 'Read answers aloud';
  Senses.follow(s);
  if (view === 'settings' || view === 'setup') { Settings.progress(s.download); Setup.progress(s.download); }
}

function renderApproval(a) {
  clearInterval(countdown);
  if (!a) return;
  $('ap-kind').textContent = a.agent ? 'Another app is asking' : 'Check before I do this';
  $('ap-title').textContent = a.title;
  $('ap-detail').textContent = a.detail;
  $('ap-image').hidden = !a.image;
  if (a.image) $('ap-image').src = 'data:image/jpeg;base64,' + a.image;
  let left = a.seconds;
  $('ap-time').textContent = `${left} s`;
  countdown = setInterval(() => { left = Math.max(0, left - 1); $('ap-time').textContent = `${left} s`; }, 1000);
}

function update(next) {
  const before = s;
  s = next;
  if (next.approval?.id !== before.approval?.id) renderApproval(next.approval);
  if (next.toast !== toast) {
    toast = next.toast;
    showToast = !!next.status;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { showToast = false; render(); }, next.attention ? 7000 : 3200);
  }
  // Answers open the drawer by themselves, without taking the keyboard.
  if (wasBusy && !next.busy && next.answer && !next.live) setOpen(true, false);
  wasBusy = next.busy;
  render();
}

function run(text) {
  if (!text.trim()) return;
  $('text').value = '';
  $('b-send').hidden = true;
  if (!s.live) setOpen(false);
  invoke('submit', { text });
}

async function toggleLive() {
  try {
    const rate = await invoke('live');
    // Zero means the page connects by itself when it is asked to.
    if (rate) Audio2.live(rate);
  } catch (e) {
    if (e === 'consent') return askConsent();
    setOpen(true);
    $('status').textContent = e;
    $('status').classList.add('attention');
  }
}
async function askConsent() {
  setOpen(true);
  setView('settings');
  await Settings.show('voice');
  Settings.note('Turn on “Allow live voice” and save to start.');
}

$('orb').addEventListener('pointerdown', e => {
  if (e.button) return;
  const [x, y] = [e.screenX, e.screenY];
  let moved = false;
  const move = m => {
    if (!moved && Math.hypot(m.screenX - x, m.screenY - y) > 6) { moved = true; done(); invoke('drag'); }
  };
  const up = () => { done(); if (!moved) setOpen(!open); };
  const done = () => { removeEventListener('pointermove', move); removeEventListener('pointerup', up); };
  addEventListener('pointermove', move);
  addEventListener('pointerup', up);
});
$('orb').addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); setOpen(!open); } });
$('grip').addEventListener('pointerdown', e => { if (!e.button && !e.target.closest('button')) invoke('drag'); });
$('pill').addEventListener('click', e => { if (!e.target.closest('button')) setOpen(true); });
$('pill-stop').onclick = () => invoke('stop');
$('pill-resume').onclick = $('b-resume').onclick = () => invoke('submit', { text: 'continue' });
$('pill-drop').onclick = $('b-drop').onclick = () => invoke('submit', { text: 'discard' });
$('b-copy').onclick = async () => { $('b-copy').textContent = await invoke('copy_answer') ? 'Copied' : 'Couldn’t copy'; setTimeout(() => { $('b-copy').textContent = 'Copy'; }, 1400); };
$('b-labels').onclick = () => invoke('clear_controls');
$('b-sum').onclick = () => run(s.ready === false ? 'read window' : 'summarize');
$('orb').onpointerenter = () => { hover = true; render(); };
$('orb').onpointerleave = () => { hover = false; render(); };
$('examples').append(...['Take a screenshot and copy it to Downloads', 'Open camera and do the tasks written in my diary', 'Reply to this email and say I’ll be late', 'Put a hat label on my forehead with the camera'].map(t => {
  const b = document.createElement('button');
  b.textContent = t;
  b.onclick = () => { setView('main'); $('text').value = t; $('b-send').hidden = false; $('text').focus(); };
  return b;
}));
$('ap-yes').onclick = () => s.approval && invoke('approve', { id: s.approval.id, yes: true });
$('ap-no').onclick = () => s.approval && invoke('approve', { id: s.approval.id, yes: false });
$('ask').onsubmit = e => { e.preventDefault(); run($('text').value); };
$('text').oninput = () => { $('b-send').hidden = !$('text').value.trim(); };
$('b-mic').onclick = () => { if (s.busy) return invoke('stop'); if (!s.listening) setOpen(false); invoke('mic'); };
$('b-live').onclick = toggleLive;
document.querySelectorAll('[data-say]').forEach(b => { b.onclick = () => run(b.dataset.say); });
$('b-settings').onclick = () => setView(view === 'settings' ? 'main' : 'settings');
$('b-brain').onclick = () => { setView('settings'); Settings.show('brain'); };
$('b-help').onclick = () => setView(view === 'help' ? 'main' : 'help');
$('b-close').onclick = () => setOpen(false);
$('b-mode').onclick = () => invoke('set_mode', { mode: NEXT[s.mode] });
$('b-safe').onclick = () => invoke('toggle', { name: 'ask', on: !s.ask });
$('b-free').onclick = () => invoke('toggle', { name: 'unleashed', on: !s.unleashed });
$('b-vision').oncontextmenu = e => { e.preventDefault(); if (s.app) invoke('exclude', { on: !s.excluded }); };
$('b-vision').onclick = () => invoke('toggle', { name: 'vision', on: !s.vision });
$('b-private').onclick = () => invoke('toggle', { name: 'private', on: !s.private });
$('b-speak').onclick = () => invoke('toggle', { name: 'speak', on: !s.speak });
$('b-quit').onclick = () => invoke('quit');
addEventListener('keydown', e => {
  if (e.key === 'Enter' && e.ctrlKey && s.approval) return invoke('approve', { id: s.approval.id, yes: true });
  if (e.key !== 'Escape') return;
  if (s.approval) return invoke('approve', { id: s.approval.id, yes: false });
  if (s.camera || s.task) return invoke('camera_closed', { reason: '' });
  if (s.busy || s.listening || s.live) return invoke('stop');
  if (!open) return;
  if (view === 'main') setOpen(false); else if (view !== 'setup') setView('main');
});
addEventListener('contextmenu', e => { if (!e.target.closest('input, textarea, .answer, code')) e.preventDefault(); });

Audio2.onLevel(v => root.style.setProperty('--level', v.toFixed(2)));
listen('state', e => update(e.payload));
listen('mic', e => e.payload ? Audio2.listen() : Audio2.close());
listen('rtc-offer', () => Audio2.rtc.offer());
listen('rtc-answer', e => Audio2.rtc.answer(e.payload));
listen('rtc-send', e => Audio2.rtc.send(e.payload));
listen('rtc-frame', e => Audio2.rtc.frame(e.payload));
listen('live-plain', e => Audio2.rtc.plain(e.payload));
listen('cue', e => Audio2.cue(e.payload));
listen('analyze', e => Senses.analyze(e.payload));
listen('camera-still', () => Senses.sendStill());
listen('sounds', e => Senses.sounds(e.payload));
// Clicking somewhere else folds the drawer away, except while something is being set up or read.
listen('click-away', () => {
  if (open && view === 'main' && !s.busy && !s.live && !s.approval && performance.now() - openedAt > 400) setOpen(false);
});
listen('open-setup', () => { setOpen(true); setView('setup'); });
listen('live-audio', e => Audio2.play(e.payload));
listen('live-flush', () => Audio2.flush());
listen('live-end', () => Audio2.endLive());
listen('speak', e => Audio2.speak(e.payload));
listen('toggle-drawer', () => setOpen(!open));
listen('open-drawer', () => setOpen(true));
listen('open-settings', () => { setOpen(true); setView('settings'); });

(async () => {
  const [state, info] = [await invoke('state'), await invoke('get_settings')];
  toast = state.toast;
  update(state);
  Settings.hotkey(info.settings.hotkey);
  Senses.sounds(info.settings.sounds && info.lists.soundRules.some(r => r.on));
  if (!info.settings.welcomed) {
    setOpen(true, false);
    setView('setup');
  }
  report();
})();
