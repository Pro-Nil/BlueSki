// The three welcome steps: what is shared, which brain, and a safe demo.
const Setup = (() => {
  const { invoke } = window.__TAURI__.core;
  const { el, chip } = Settings;
  const box = document.getElementById('view-setup');
  const TITLES = ['What Blueski uses and shares', 'Choose your AI brain', 'See it work, safely'];
  let step = 1, agreed = false, checks = {}, servers = null, error = '';

  const row = (name, ok, text, page) => el('div', { className: 'line' }, el('i', { className: ok ? 'dot on' : 'dot' }), el('span', {}, name, el('small', { textContent: text })),
    ok ? el('small', { textContent: 'Allowed' }) : el('button', { type: 'button', className: 'btn small', textContent: 'Open settings', onclick: () => invoke('open_settings_page', { page }) }));

  function first() {
    return [
      el('p', { textContent: 'Built-in commands, routines, camera tracking and on-device speech stay on this PC. Tasks and questions send your words, visible text and a picture of the current window to the AI brain you choose. Passwords and keys that Blueski recognises are blacked out first.' }),
      el('label', { className: 'tick' }, el('input', { type: 'checkbox', checked: agreed, onchange: e => { agreed = e.target.checked; draw(); } }), 'I understand what is shared with the brain I choose'),
      row('Microphone', checks.microphone, 'For talking to Blueski', 'microphone'),
      row('Camera', checks.camera, 'Only when you ask for it', 'camera'),
      el('small', { textContent: 'Blueski can’t control apps that run as administrator unless it does too.' }),
    ];
  }

  function second() {
    const info = Settings.data(), draft = Settings.draft();
    const own = info.brains.filter(b => ['Codex', 'Claude Code', 'Antigravity'].includes(b.name));
    return [
      el('p', { textContent: 'These use a subscription you already have. The dot is green when one is ready.' }),
      ...own.map(b => el('button', { type: 'button', className: 'pick' + (draft.brain === b.id ? ' on' : ''), disabled: !!b.problem, onclick: () => { draft.brain = b.id; draw(); } }, el('i', { className: b.problem ? 'dot' : 'dot on' }), el('span', {}, b.name, b.problem && el('small', { textContent: b.problem })), draft.brain === b.id && !b.problem && el('small', { textContent: 'Chosen' }))),
      el('p', { textContent: servers ? 'AI servers on this PC' : 'Looking for AI servers on this PC…' }),
      servers && el('div', { className: 'opts' }, ...servers.map(f => chip(`${f.name} :${f.port}`, draft.brain === 'local' && draft.port === f.port, () => {
        if (!f.on) { error = `${f.name} isn’t running.`; return draw(); }
        const local = info.brains.find(b => b.name === 'Local server');
        draft.brain = local.id; draft.port = f.port; draft.models[local.name] = f.models[0] || f.suggested; error = ''; draw();
      }, f.on))),
      el('small', { textContent: 'You can add a Gemini, OpenAI or OpenRouter key later in Settings.' }),
    ];
  }

  function third() {
    const info = Settings.data();
    return [
      el('p', { textContent: 'The demo shows how Blueski looks at a window, points at something and asks first. It never clicks or sends anything.' }),
      el('button', { type: 'button', className: 'btn primary', textContent: 'Run the safe demo', onclick: async () => { if (await finish()) invoke('demo'); } }),
      info.speechModels.english ? el('small', { textContent: 'Speech recognition is ready.' }) : Settings.downloader(draw),
      el('p', { textContent: 'Hold Alt+Space to talk, or tap it to open this. Press Esc twice anywhere to stop everything.' }),
    ];
  }

  async function finish() {
    const draft = Settings.draft();
    draft.welcomed = true;
    try { await invoke('save_settings', { settings: draft }); } catch (e) { error = String(e); draw(); return false; }
    setView('main');
    setOpen(false);
    return true;
  }

  function draw() {
    box.replaceChildren(
      el('header', {}, el('h2', { textContent: TITLES[step - 1] }), el('span', { className: 'space' }), el('small', { textContent: `Step ${step} of 3` })),
      el('div', { className: 'setup-body' }, ...[first, second, third][step - 1]().filter(Boolean)),
      el('div', { className: 'row' },
        step > 1 ? el('button', { type: 'button', className: 'btn', textContent: 'Back', onclick: () => { step--; draw(); } }) : el('span'),
        el('span', { className: 'note', role: 'alert', textContent: error }),
        el('button', { type: 'button', className: 'btn primary', textContent: step < 3 ? 'Continue' : 'Finish', disabled: step === 1 && !agreed, onclick: () => { if (step === 3) return finish(); step++; error = ''; draw(); } })));
  }

  async function start() {
    [step, error] = [1, ''];
    await Settings.prepare();
    checks = await invoke('checks');
    draw();
    servers = await invoke('local_servers');
    if (step === 2) draw();
  }
  // Windows' settings may have changed while the user was there.
  addEventListener('focus', async () => { if (!box.hidden && step === 1) { checks = await invoke('checks'); draw(); } });

  return { start, progress: () => {} };
})();
