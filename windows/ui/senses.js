// Camera, hand and face tracking, and sound recognition. All of it runs on this PC.
const Senses = (() => {
  const { invoke } = window.__TAURI__.core;
  const $ = id => document.getElementById(id);
  const here = p => new URL(`vendor/${p}`, location.href).href;
  const cam = $('cam-video');
  let stream = null, wanted = null, opening = 0, timer = 0, loop = 0;

  // The two engines share one global name while loading, so they load one after the other.
  let queue = Promise.resolve();
  const once = make => { let p; return () => p ??= (queue = queue.catch(() => {}).then(make)); };
  const eyes = once(async () => {
    const { HandLandmarker, FaceDetector } = await import(here('vision_bundle.mjs'));
    const files = { wasmLoaderPath: here('vision_wasm_internal.js'), wasmBinaryPath: here('vision_wasm_internal.wasm') };
    const hands = await HandLandmarker.createFromOptions(files, { baseOptions: { modelAssetPath: here('hand_landmarker.task') }, runningMode: 'IMAGE', numHands: 4 });
    const faces = await FaceDetector.createFromOptions(files, { baseOptions: { modelAssetPath: here('blaze_face_short_range.tflite') }, runningMode: 'IMAGE' });
    return { hands, faces };
  });
  const ears = once(async () => {
    const { AudioClassifier } = await import(here('audio_bundle.mjs'));
    const files = { wasmLoaderPath: here('audio_wasm_internal.js'), wasmBinaryPath: here('audio_wasm_internal.wasm') };
    return AudioClassifier.createFromOptions(files, { baseOptions: { modelAssetPath: here('yamnet.tflite') }, maxResults: 6 });
  });

  function find({ hands, faces }, source, w, h, flip) {
    const x = v => flip ? 1 - v : v;
    return {
      aspect: w / h,
      hands: hands.detect(source).landmarks.map(l => l.map(p => [x(p.x), p.y])),
      faces: faces.detect(source).detections.map(d => { const b = d.boundingBox; return [flip ? 1 - (b.originX + b.width) / w : b.originX / w, b.originY / h, b.width / w, b.height / h]; }),
    };
  }

  // One picture of a window, for a live window task.
  async function analyze(data) {
    try {
      const e = await eyes();
      const img = await createImageBitmap(new Blob([Uint8Array.from(atob(data), c => c.charCodeAt(0))], { type: 'image/jpeg' }));
      const marks = find(e, img, img.width, img.height, false);
      img.close();
      invoke('landmarks', { marks });
    } catch { invoke('camera_closed', { reason: 'model' }); }
  }

  const still = (quality = .9, edge = 1280) => {
    const [w, h] = [cam.videoWidth, cam.videoHeight];
    if (!w) return null;
    const k = Math.min(1, edge / Math.max(w, h));
    const c = document.createElement('canvas');
    [c.width, c.height] = [Math.round(w * k), Math.round(h * k)];
    // Not mirrored, so writing reads the right way round.
    c.getContext('2d').drawImage(cam, 0, 0, c.width, c.height);
    return c.toDataURL('image/jpeg', quality).split(',')[1];
  };
  const photo = useFor => { const jpeg = still(); return jpeg ? invoke('camera_photo', { jpeg, useFor }) : Promise.reject('The camera isn’t ready yet.'); };

  function off() {
    opening++;
    clearInterval(timer);
    cancelAnimationFrame(loop);
    stream?.getTracks().forEach(t => t.stop());
    stream = null;
    cam.srcObject = null;
  }

  async function on() {
    off();
    const mine = opening;
    try {
      const got = await navigator.mediaDevices.getUserMedia({ video: { width: { ideal: 1280 }, height: { ideal: 720 } } });
      if (mine !== opening) return got.getTracks().forEach(t => t.stop());
      stream = got;
      cam.srcObject = got;
      got.getVideoTracks()[0].onended = () => mine === opening && invoke('camera_closed', { reason: 'NotFoundError' });
      await cam.play();
      return mine === opening;
    } catch (e) {
      if (mine === opening) invoke('camera_closed', { reason: e.name || 'other' });
    }
  }

  // Two seconds to get ready, and long enough for the picture to settle.
  function countdown() {
    let left = 2;
    const show = () => { $('cam-tag').textContent = `Taking a photo in ${left}`; };
    show();
    clearInterval(timer);
    timer = setInterval(() => { left--; if (left > 0) return show(); clearInterval(timer); snap(); }, 900);
  }
  const snap = () => { clearInterval(timer); photo('request').catch(() => { timer = setTimeout(snap, 200); }); };

  async function track() {
    let e;
    const mine = opening;
    try { e = await eyes(); } catch { if (mine === opening) invoke('camera_closed', { reason: 'model' }); return; }
    let last = 0;
    const step = t => {
      if (mine !== opening) return;
      loop = requestAnimationFrame(step);
      if (t - last < 60 || !cam.videoWidth) return;
      last = t;
      invoke('landmarks', { marks: find(e, cam, cam.videoWidth, cam.videoHeight, true) });
    };
    loop = requestAnimationFrame(step);
  }

  // Follows Blueski's state: opens, closes, counts down or tracks.
  async function follow(s) {
    const next = !s.camera ? null : s.task ? 'track' : s.camera.count ? 'count' : 'look';
    const shown = !!s.camera || !!s.task;
    $('camera').hidden = !shown || !!s.approval;
    if (shown) draw(s);
    if (next === wanted) return;
    wanted = next;
    if (!next) return off();
    const ok = (stream && cam.readyState > 1) || await on();
    if (!ok || wanted !== next) return;
    clearInterval(timer);
    if (next === 'count') countdown(); else $('cam-tag').textContent = 'Live camera';
    if (next === 'track') track();
  }

  function draw(s) {
    const t = s.task;
    $('cam-frame').hidden = !s.camera;
    $('cam-text').textContent = t ? t.note : s.camera.hint;
    $('cam-count').hidden = !t?.sharing;
    if (t?.sharing) $('cam-count').textContent = `${t.sent} of 30 pictures shared with ${t.brain}`;
    $('cam-list').hidden = !t || t.camera || !t.badges.length;
    $('cam-list').textContent = t ? t.badges.map(b => b.text).join(' · ') : '';
    $('cam-badges').replaceChildren(...(t && t.camera ? t.badges : []).map(b => {
      const e = document.createElement('span');
      e.textContent = b.text;
      // Pictures sent to a brain are not mirrored, but the view here is.
      e.style.left = `${(t.sharing ? 1 - b.x : b.x) * 100}%`;
      e.style.top = `${b.y * 100}%`;
      return e;
    }));
    const show = { 'cam-allow': !!t?.asking, 'cam-snap': !t && s.camera?.count, 'cam-read': !t && s.camera && !s.camera.count, 'cam-save': !t && s.camera && !s.camera.count };
    for (const [id, on] of Object.entries(show)) $(id).hidden = !on;
    $('cam-close').textContent = t ? (t.asking ? 'Don’t share' : 'End') : s.camera?.count ? 'Cancel' : 'Close';
  }

  $('cam-allow').onclick = () => invoke('task_allow');
  $('cam-snap').onclick = snap;
  const use = name => () => photo(name).catch(e => { $('cam-text').textContent = e; });
  $('cam-read').onclick = use('read');
  $('cam-save').onclick = use('save');
  $('cam-close').onclick = () => invoke('camera_closed', { reason: '' });

  // ---- Sounds ----
  let hearing = null, wantsSounds = false;
  async function sounds(on) {
    wantsSounds = on;
    if (!on) { hearing?.stop(); hearing = null; return; }
    if (hearing) return;
    const me = hearing = { stop: () => {} };
    let mic;
    try {
      const brain = await ears();
      mic = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
      const ctx = new AudioContext({ sampleRate: 16000 });
      me.stop = () => { mic.getTracks().forEach(t => t.stop()); ctx.close(); };
      if (hearing !== me) return me.stop();
      await ctx.audioWorklet.addModule('worklet.js');
      const tap = new AudioWorkletNode(ctx, 'tap');
      // The model hears just under a second at a time. Windows overlap, so a clap is never cut in half.
      const size = 15600, ring = new Float32Array(size);
      let filled = 0, since = 0;
      tap.port.onmessage = e => {
        const c = e.data;
        ring.copyWithin(0, c.length);
        for (let i = 0; i < c.length; i++) ring[size - c.length + i] = c[i] / 32768;
        filled += c.length; since += c.length;
        if (filled < size || since < size / 2 || hearing !== me) return;
        since = 0;
        const top = brain.classify(ring, 16000)[0]?.classifications[0]?.categories || [];
        const heard = top.filter(x => x.score >= .25).map(x => [x.categoryName, x.score]);
        if (heard.length) invoke('heard_sounds', { heard });
      };
      ctx.createMediaStreamSource(mic).connect(tap);
      mic.getAudioTracks()[0].onended = () => { if (hearing === me) { me.stop(); hearing = null; setTimeout(() => wantsSounds && sounds(true), 5000); } };
    } catch (e) {
      mic?.getTracks().forEach(t => t.stop());
      if (hearing !== me) return;
      hearing = null;
      invoke('mic_failed', { reason: e.name || '' });
    }
  }

  return { follow, analyze, sounds, sendStill: () => { const jpeg = still(.74, 800); if (jpeg) invoke('camera_photo', { jpeg, useFor: 'live' }); }, eyes, ears };
})();
