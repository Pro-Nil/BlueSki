const Settings = (() => {
  const { invoke } = window.__TAURI__.core;
  const $ = id => document.getElementById(id);
  let info = null, draft = null, tab = 'brain', keys = {}, models = {}, download = null, loading = null, servers = null, filter = '', form = {};

  // Builds elements without ever treating text as HTML.
  function el(tag, props = {}, ...kids) {
    const e = document.createElement(tag);
    for (const [k, v] of Object.entries(props)) {
      if (k.startsWith('on')) e[k] = v; else if (k in e && k !== 'list') e[k] = v; else e.setAttribute(k, v);
    }
    e.append(...kids.filter(k => k != null && k !== false));
    return e;
  }
  const card = (title, ...kids) => el('div', { className: 'card' }, title && el('h3', { textContent: title }), ...kids);
  const field = (label, input, hint) => el('label', { className: 'field' }, el('span', { textContent: label }), input, hint && el('small', { textContent: hint }));
  const toggle = (label, hint, on, set) => el('label', { className: 'switch' }, el('span', {}, label, hint && el('small', { textContent: hint })), el('input', { type: 'checkbox', role: 'switch', checked: on, onchange: e => set(e.target.checked) }));
  const chip = (label, on, pick, dot) => el('button', { type: 'button', className: 'chip' + (on ? ' on' : ''), 'aria-pressed': on, onclick: pick }, dot != null && el('i', { className: dot ? 'on' : '' }), label);
  const note = t => { $('s-note').textContent = t || ''; };

  function keyField(account) {
    const saved = info.keys[account];
    const input = el('input', { type: 'password', placeholder: saved ? 'Saved. Paste a new key to replace it' : 'Paste your key', autocomplete: 'off', value: keys[account] ?? '', oninput: e => { keys[account] = e.target.value; } });
    const remove = saved && el('button', { type: 'button', className: 'btn small', textContent: 'Remove', onclick: async () => { await invoke('set_key', { account, key: '' }); delete keys[account]; info.keys[account] = false; draw(); } });
    return field(`${account} API key`, el('div', { className: 'inline' }, input, remove), 'Kept in Windows Credential Manager on this PC.');
  }

  function brain() {
    const cur = info.brains.find(b => b.id === draft.brain);
    const pick = list => el('div', { className: 'opts' }, ...list.map(b => chip(b.name, b.id === draft.brain, () => { draft.brain = b.id; note(); draw(); }, !b.problem)));
    const names = ['Codex', 'Claude Code', 'Antigravity'];
    const model = draft.models[cur.name] ?? '';
    const list = models[cur.id];
    const input = list
      ? el('select', { onchange: e => { draft.models[cur.name] = e.target.value; } }, ...['', ...new Set([...list, ...(model ? [model] : [])])].map(m => el('option', { value: m, textContent: m || `Default${cur.defaultModel ? ` (${cur.defaultModel})` : ''}`, selected: m === model })))
      : el('input', { value: model, placeholder: cur.defaultModel || 'Default', spellcheck: false, oninput: e => { draft.models[cur.name] = e.target.value.trim(); } });
    const find = el('button', { type: 'button', className: 'btn small', textContent: loading === cur.id ? 'Loading…' : 'List models', disabled: !!loading, onclick: async () => {
      loading = cur.id; note(); draw();
      try { models[cur.id] = await invoke('list_models', { brain: cur.id }); } catch (e) { note(e); }
      loading = null; draw();
    } });
    const scan = el('button', { type: 'button', className: 'btn small', textContent: loading === 'scan' ? 'Looking…' : 'Find servers', disabled: !!loading, onclick: async () => {
      loading = 'scan'; draw();
      servers = await invoke('local_servers');
      loading = null; draw();
    } });
    const found = servers && el('div', { className: 'opts' }, ...servers.map(f => chip(`${f.name} :${f.port}`, draft.port === f.port, () => {
      draft.port = f.port;
      if (f.models.length) { draft.models[cur.name] = f.models[0]; models[cur.id] = f.models; }
      note(f.on ? '' : `${f.name} isn’t running. Start it and load a model such as ${f.suggested}.`);
      draw();
    }, f.on)));
    const ideas = !list && cur.suggestions.length > 0 && el('div', { className: 'opts' }, ...cur.suggestions.map(m => chip(m, model === m, () => { draft.models[cur.name] = m; draw(); })));
    return [
      card('Subscriptions, no API key', pick(info.brains.filter(b => names.includes(b.name)))),
      card('API keys and local servers', pick(info.brains.filter(b => !names.includes(b.name)))),
      card(cur.name,
        cur.problem && !cur.key && el('small', { textContent: cur.problem }),
        cur.key && keyField(cur.name),
        cur.name === 'Local server' && field('Port', el('input', { type: 'number', min: 1, max: 65535, value: draft.port, oninput: e => { draft.port = Math.min(65535, Math.max(1, +e.target.value || 11434)); } }), 'Ollama uses 11434, LM Studio 1234, vLLM 8000.'),
        cur.name === 'Local server' && el('div', { className: 'inline' }, scan),
        cur.name === 'Local server' && found,
        field('Model', el('div', { className: 'inline' }, input, find)),
        ideas,
        cur.name === 'Codex' && toggle('Faster replies', 'Uses Codex’s priority tier when your plan has it', draft.fast, v => { draft.fast = v; })),
      card(null, field('Your preferences', el('textarea', { maxLength: 400, placeholder: 'For example: keep answers short, use British spelling', value: draft.preferences, oninput: e => { draft.preferences = e.target.value; } }))),
    ];
  }

  const english = () => !draft.language || draft.language.startsWith('en');
  const speechReady = () => info.speechModels[english() ? 'english' : 'many'];
  const downloader = again => download != null
    ? el('div', { className: 'field' }, el('small', { className: 'dl-text', textContent: `Downloading… ${download}%` }), el('progress', { className: 'dl-bar', max: 100, value: download }))
    : el('div', { className: 'switch' }, el('span', {}, 'Speech model needed', el('small', { textContent: 'One download of 148 MB from Hugging Face. After that, speech works offline.' })),
        el('button', { type: 'button', className: 'btn small primary', textContent: 'Download', onclick: async () => {
          download = 0; note(); again();
          const lang = draft.language;
          try { await invoke('download_speech', { language: lang }); info.speechModels[!lang || lang.startsWith('en') ? 'english' : 'many'] = true; } catch (e) { note(e); }
          download = null; again();
        } }));

  const auto = async (op, a = '', b = '', c = '') => {
    try { info.lists = await invoke('automation', { op, a: String(a), b: String(b), c: String(c) }); note(); draw(); return true; } catch (e) { note(e); return false; }
  };
  const line = (title, sub, ...buttons) => el('div', { className: 'line' }, el('span', {}, title, sub && el('small', { textContent: sub })), ...buttons);
  const small = (text, onclick, primary) => el('button', { type: 'button', className: 'btn small' + (primary ? ' primary' : ''), textContent: text, onclick });
  const keep = (name, props) => el('input', { spellcheck: false, ...props, value: form[name] || '', oninput: e => { form[name] = e.target.value; } });

  function soundCard() {
    const L = info.lists, q = filter.toLowerCase();
    const pick = () => info.soundNames.filter(n => n.toLowerCase().includes(filter.toLowerCase())).slice(0, 80);
    const options = () => pick().map(n => el('option', { value: n, textContent: n, selected: n === form.sound }));
    const list = el('select', { onchange: e => { form.sound = e.target.value; } }, ...options());
    return card('Sound triggers',
      toggle('Listen for sounds', 'Runs a command when this PC hears a chosen sound. Sound stays on this PC. The microphone stays on while this is on.', draft.sounds, v => { draft.sounds = v; invoke('toggle', { name: 'sounds', on: v }); }),
      draft.sounds && L.lastSound && el('small', { textContent: `Last heard: ${L.lastSound[0]} (${Math.round(L.lastSound[1] * 100)}%)` }),
      ...L.soundRules.map(r => el('div', { className: 'line' }, el('input', { type: 'checkbox', checked: r.on, 'aria-label': `Use ${r.sound}`, onchange: e => auto('sound-on', r.id, e.target.checked) }), el('span', {}, r.sound, el('small', { textContent: r.action })), small('Remove', () => auto('sound-remove', r.id)))),
      el('div', { className: 'inline' }, el('input', { className: 'half', value: filter, placeholder: `Search ${info.soundNames.length} sounds`, 'aria-label': 'Search sounds', oninput: e => { filter = e.target.value; list.replaceChildren(...options()); } }), list),
      el('div', { className: 'inline' }, keep('soundDo', { placeholder: 'What to do, for example: pause the music', 'aria-label': 'What to do' }), small('Add', async () => {
        if (await auto('sound', list.value, form.soundDo || '')) { form.soundDo = ''; if (!draft.sounds) { draft.sounds = true; await invoke('toggle', { name: 'sounds', on: true }); } draw(); }
      })));
  }

  function voice() {
    const live = info.live.find(l => l.id === draft.liveProvider);
    const company = { gemini: 'Google', 'open-ai': 'OpenAI', 'open-router': 'OpenRouter and the model’s maker' }[live.id];
    const titles = { gemini: 'Gemini Live', 'open-ai': 'OpenAI Realtime', 'open-router': 'OpenRouter' };
    const pace = { quick: 'Quick', relaxed: 'Relaxed', long: 'Long' };
    return [
      card('Speech recognition',
        el('div', { className: 'opts' }, chip('On this PC', !draft.windowsSpeech, () => { draft.windowsSpeech = false; draw(); }), chip('Windows speech', draft.windowsSpeech, () => { draft.windowsSpeech = true; draw(); })),
        draft.windowsSpeech ? el('small', { textContent: 'Uses Windows’ online speech recognition, so your voice goes to Microsoft. Turn it on in Windows first.' })
          : speechReady() ? el('small', { textContent: 'Ready. Your voice stays on this PC.' }) : downloader(draw),
        draft.windowsSpeech && small('Open Windows speech settings', () => invoke('open_settings_page', { page: 'speech' })),
        field('Language', el('select', { onchange: e => { draft.language = e.target.value; draw(); } }, ...info.languages.map(([id, name]) => el('option', { value: id, textContent: name, selected: id === draft.language }))), english() ? null : 'Built-in commands are in English. Other languages work through your AI brain.')),
      card('When you pause',
        el('div', { className: 'opts' }, ...Object.entries(pace).map(([id, name]) => chip(name, draft.pace === id, () => { draft.pace = id; draw(); }))),
        el('small', { textContent: { quick: 'Acts about 0.7 seconds after you stop.', relaxed: 'Waits about 1.7 seconds.', long: 'Waits about 3 seconds, for longer thoughts.' }[draft.pace] }),
        toggle('Smart pauses', 'Waits longer when a sentence sounds unfinished', draft.smartPauses, v => { draft.smartPauses = v; }),
        toggle('Quiet actions', 'Skips routine confirmations. Answers, approvals and errors still show', draft.quiet, v => { draft.quiet = v; }),
        toggle('Sound cues', 'Soft chimes for start, stop, done and problems', draft.cues, v => { draft.cues = v; })),
      card('Live voice',
        toggle('Allow live voice', `A spoken conversation that can use your apps, files and camera. While it is on, your microphone sound and pictures of the current window are sent to ${company}.`, draft.liveConsent, v => { draft.liveConsent = v; }),
        el('div', { className: 'opts' }, ...info.live.map(l => chip(titles[l.id], l.id === live.id, () => { draft.liveProvider = l.id; draft.liveModel = ''; draw(); }))),
        keyField(live.account),
        field('Model', el('input', { value: draft.liveModel, placeholder: live.model, spellcheck: false, oninput: e => { draft.liveModel = e.target.value.trim(); } })),
        el('div', { className: 'opts' }, ...live.suggestions.map(m => chip(m, (draft.liveModel || live.model) === m, () => { draft.liveModel = m === live.model ? '' : m; draw(); }))),
        live.id === 'open-ai' && toggle('Direct connection', 'Uses WebRTC for quicker replies and smoother screen video. Falls back by itself', draft.webrtc, v => { draft.webrtc = v; })),
      soundCard(),
      card('Microphone and camera', el('div', { className: 'inline' }, small('Microphone access', () => invoke('open_settings_page', { page: 'microphone' })), small('Camera access', () => invoke('open_settings_page', { page: 'camera' })))),
    ];
  }

  function automation() {
    const L = info.lists, t = L.target;
    const now = (name, label, hint) => toggle(label, hint, draft[name], v => { draft[name] = v; if (name === 'unleashed') draft.ask = false; invoke('toggle', { name, on: v }); });
    const flag = (name, label, hint) => toggle(label, hint, draft[name], v => { draft[name] = v; });
    return [
      card('How it acts',
        now('unleashed', 'Unleash', 'No confirmations, and no blocks on shortcuts, addresses, private windows or terminals. Stays on until you turn it off'),
        now('companion', 'Flying companion', 'Shows where Blueski is about to act'),
        flag('watch', 'Watch the window while planning', 'Starts again if the window changes a lot before the plan is ready'),
        flag('continuous', 'Fast steps', 'Starts acting while the brain is still answering'),
        flag('chunks', 'Act while you speak', 'In hands-free, clear phrases run before the sentence ends'),
        flag('strict', 'Check every result', 'A second look by the brain before a task counts as finished. Slower'),
        flag('learn', 'Remember shortcuts', 'Repeats a task that worked without asking the brain again')),
      L.reflexes.length > 0 && card(`Remembered shortcuts (${L.reflexes.length})`,
        el('small', { textContent: 'Forgotten after 14 unused days. Typed text is never kept.' }),
        ...L.reflexes.map(r => line(r.intent, `${r.app}${r.host ? ` · ${r.host}` : ''} · ${r.steps} step${r.steps === 1 ? '' : 's'} · used ${r.hits}×`, small('Forget', () => auto('reflex-forget', r.id)))),
        small('Forget all', () => auto('reflex-clear'))),
      card('Routines',
        el('small', { textContent: 'Up to six built-in commands under one name. Use {blank} for a part you fill in. Run one by typing its name, or “run routine …”.' }),
        ...L.routines.map(r => line(r.name, r.steps.join(' → '), small('Run', () => { setView('main'); setOpen(false); invoke('submit', { text: `run routine ${r.name}` }); }), small('Edit', () => { form.rName = r.name; form.rSteps = r.steps.join('; '); draw(); }), small('Remove', () => auto('routine-remove', r.id)))),
        keep('rName', { placeholder: 'Name, for example: morning', 'aria-label': 'Routine name' }),
        el('div', { className: 'inline' }, keep('rSteps', { placeholder: 'open Notepad; type hello; press enter', 'aria-label': 'Steps, separated by semicolons' }), small('Save', async () => { if (await auto('routine', form.rName || '', form.rSteps || '')) { form.rName = form.rSteps = ''; draw(); } }))),
      card('App notes',
        el('small', { textContent: t ? `Tips the brain gets when you use ${t.app}. For example: “S scales, G moves”.` : 'Click an app first, then add tips for it here.' }),
        ...L.notes.map(n => line(n.app, n.note, small('Remove', () => auto('note', n.exe, n.app, '')))),
        t && el('div', { className: 'inline' }, keep('note', { placeholder: `Note about ${t.app}`, maxLength: 500, 'aria-label': `Note about ${t.app}` }), small('Add', async () => { if (await auto('note', t.exe, t.app, form.note || '')) { form.note = ''; draw(); } }))),
      ...control(),
      card('Pointer helper',
        el('small', { textContent: 'Optional. A small vision model that finds buttons a window doesn’t name. It gets a picture of the window.' }),
        field('Address', el('input', { value: draft.pointerUrl, placeholder: 'http://127.0.0.1:8000/v1', spellcheck: false, oninput: e => { draft.pointerUrl = e.target.value.trim(); } }), 'This PC, https or wss.'),
        field('Model', el('input', { value: draft.pointerModel, placeholder: 'Default', spellcheck: false, oninput: e => { draft.pointerModel = e.target.value.trim(); } })),
        field('Key', el('input', { type: 'password', placeholder: info.pointerKey ? 'Saved. Paste a new key to replace it' : 'If it needs one', autocomplete: 'off', value: keys.pointer ?? '', oninput: e => { keys.pointer = e.target.value; } }))),
    ];
  }

  function control() {
    const example = info.mcpPath && `{ "mcpServers": { "blueski": { "command": ${JSON.stringify(info.mcpPath)} } } }`;
    const capture = e => {
      if (['Tab'].includes(e.key) && !e.ctrlKey && !e.altKey) return;
      e.preventDefault();
      const key = { ' ': 'space', ArrowUp: 'up', ArrowDown: 'down', ArrowLeft: 'left', ArrowRight: 'right' }[e.key] || (e.code.startsWith('Key') ? e.code.slice(3) : e.code.startsWith('Digit') ? e.code.slice(5) : e.key);
      if (['Control', 'Alt', 'Shift', 'Meta', 'AltGraph'].includes(e.key)) return;
      draft.hotkey = [e.ctrlKey && 'ctrl', e.altKey && 'alt', e.shiftKey && 'shift', e.metaKey && 'win', key.toLowerCase()].filter(Boolean).join('+');
      e.target.value = draft.hotkey;
    };
    return [
      card('Talk key', field('Hold to talk, tap to open', el('input', { value: draft.hotkey, spellcheck: false, onkeydown: capture }), 'Click here and press the keys you want. Alt+Space normally opens a window’s own menu, so that menu is unavailable while Blueski runs.')),
      card('Other AI apps',
        toggle('Allow requests over MCP', 'Apps such as Claude Desktop can ask Blueski to look or act. You approve every request.', draft.mcp, v => { draft.mcp = v; draw(); }),
        draft.mcp && (example ? el('code', { textContent: example }) : el('small', { textContent: 'blueski-mcp.exe wasn’t found beside Blueski.' }))),
    ];
  }

  let update = '';
  function privacy() {
    const look = async () => {
      update = 'Checking…'; draw();
      try { const m = await invoke('check_update'); update = m || 'Blueski is up to date.'; } catch (e) { update = e; }
      draw();
    };
    return [
      card('Never look at these apps', field('App or window names, separated by commas', el('input', { value: draft.excluded.join(', '), placeholder: 'Banking, Signal', spellcheck: false, oninput: e => { draft.excluded = e.target.value.split(',').map(x => x.trim()).filter(Boolean); } }), 'Password managers are always left out.')),
      card('What leaves this PC',
        el('small', { textContent: 'Built-in commands, routines, camera tracking, sound triggers and on-device speech stay here.' }),
        el('small', { textContent: 'Tasks and questions send your request, the names of controls, visible text and, with Vision on, a picture of the current window to the brain you chose.' }),
        el('small', { textContent: 'Passwords, keys and card numbers that Blueski recognises are blacked out first. It can miss some, so close anything very sensitive.' })),
      card('About',
        el('small', { textContent: `Blueski ${info.version} for Windows` }),
        update && (typeof update === 'string' ? el('small', { textContent: update }) : line(`Version ${update.version} is ready`, update.notes, small('Open release', () => invoke('open_update').catch(note), true))),
        el('div', { className: 'inline' }, small('Check for updates', look), small('Safe demo', () => { setOpen(false); invoke('demo'); }), small('Set up again', () => setView('setup')))),
    ];
  }

  function draw() {
    if (!info) return;
    const body = $('tab-body'), top = body.scrollTop;
    document.querySelectorAll('[data-tab]').forEach(b => b.setAttribute('aria-selected', b.dataset.tab === tab));
    body.replaceChildren(...{ brain, voice, automation, privacy }[tab]().filter(Boolean));
    body.scrollTop = top;
  }

  async function load() {
    info = await invoke('get_settings');
    draft = structuredClone(info.settings);
    keys = {};
    form = {};
    update = '';
    note();
    draw();
  }

  async function save() {
    try {
      await invoke('save_settings', { settings: draft });
      // After saving, because the pointer helper's key belongs to its address.
      for (const [account, key] of Object.entries(keys)) if (key.trim()) await invoke('set_key', { account, key });
      document.documentElement.dataset.voice = draft.language;
      hotkey(draft.hotkey);
      setView('main');
    } catch (e) { note(String(e)); }
  }
  const hotkey = k => document.querySelectorAll('.hotkey').forEach(e => { e.textContent = k.split('+').map(p => p[0].toUpperCase() + p.slice(1)).join('+'); });

  document.querySelectorAll('[data-tab]').forEach(b => { b.onclick = () => { tab = b.dataset.tab; $('tab-body').scrollTop = 0; note(); draw(); }; });
  $('s-cancel').onclick = () => setView('main');
  $('s-save').onclick = save;

  return {
    el, chip, downloader, data: () => info, draft: () => draft, prepare: async () => { info = await invoke('get_settings'); draft = structuredClone(info.settings); keys = {}; document.documentElement.dataset.voice = draft.language; },
    load, note, hotkey,
    show: async t => { tab = t; $('tab-body').scrollTop = 0; await load(); },
    progress: p => {
      if (p == null) return;
      download = p;
      document.querySelectorAll('.dl-bar').forEach(b => { b.value = p; });
      document.querySelectorAll('.dl-text').forEach(b => { b.textContent = `Downloading… ${p}%`; });
    },
  };
})();
