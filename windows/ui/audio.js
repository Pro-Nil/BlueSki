// Microphone, playback and spoken answers. The microphone is only open while listening or in a live conversation.
const Audio2 = (() => {
  const { invoke } = window.__TAURI__.core;
  let rec = null;   // { ctx, stream, chunks, ... } while the microphone is open
  let out = null;   // { ctx, at, playing } while a live conversation can play sound
  let peer = null;  // the page's own connection to OpenAI, when it is used
  let session = 0;  // goes up on every start and stop, so a slow start cannot outlive its stop
  const onLevel = [];

  const b64 = bytes => {
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
    return btoa(s);
  };
  const level = chunk => {
    let sum = 0;
    for (const v of chunk) sum += v * v;
    return Math.sqrt(sum / chunk.length) / 32768;
  };
  const report = v => onLevel.forEach(f => f(Math.min(1, v * 9)));

  async function open(rate, onChunk) {
    close();
    const mine = ++session;
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1 } });
    } catch (e) {
      if (mine === session) invoke('mic_failed', { reason: e.name || '' });
      return false;
    }
    if (mine !== session) { stream.getTracks().forEach(t => t.stop()); return false; }
    const ctx = new AudioContext({ sampleRate: rate });
    try {
      await ctx.audioWorklet.addModule('worklet.js');
    } catch {
      stream.getTracks().forEach(t => t.stop());
      ctx.close();
      if (mine === session) invoke('mic_failed', { reason: '' });
      return false;
    }
    if (mine !== session) { stream.getTracks().forEach(t => t.stop()); ctx.close(); return false; }
    const tap = new AudioWorkletNode(ctx, 'tap');
    tap.port.onmessage = e => { if (mine === session) { last = performance.now(); report(level(e.data)); onChunk(e.data); } };
    ctx.createMediaStreamSource(stream).connect(tap);
    // A microphone can go silent without saying so, for example after sleep. Start it again once, then give up.
    let last = performance.now(), again = false;
    const watch = setInterval(() => {
      if (mine !== session) return clearInterval(watch);
      if (performance.now() - last < 2000) return;
      if (again) { clearInterval(watch); close(); invoke('mic_failed', { reason: 'NotReadableError' }); return; }
      again = true; last = performance.now(); ctx.resume();
    }, 500);
    // Unplugging the microphone ends the recording instead of leaving it stuck.
    stream.getAudioTracks()[0].onended = () => { if (mine === session) { close(); invoke('mic_failed', { reason: 'NotFoundError' }); } };
    rec = { ctx, stream };
    return true;
  }

  function close() {
    session++;
    if (rec) {
      rec.stream.getTracks().forEach(t => t.stop());
      rec.ctx.close();
      rec = null;
    }
    report(0);
  }

  // Joins small pieces so there are fewer messages.
  const batches = (count, send) => {
    let batch = [];
    return c => {
      batch.push(c);
      if (batch.length < count) return;
      const all = new Int16Array(batch.reduce((n, x) => n + x.length, 0));
      let at = 0;
      for (const x of batch) { all.set(x, at); at += x.length; }
      batch = [];
      send(b64(new Uint8Array(all.buffer)));
    };
  };

  // Sound goes to Blueski as it arrives. Deciding when someone is speaking happens there.
  async function listen() {
    cancelSpeech();
    await open(16000, batches(3, pcm => invoke('mic_audio', { pcm })));
  }

  async function live(rate) {
    cancelSpeech();
    endLive();
    out = { ctx: new AudioContext({ sampleRate: 24000 }), at: 0, playing: new Set() };
    if (!await open(rate, batches(3, pcm => invoke('live_audio', { pcm })))) endLive();
  }

  // ---- WebRTC: sound and screen video straight to OpenAI. The key never reaches this page. ----
  async function offer() {
    endPeer();
    cancelSpeech();
    const send = (kind, data = '') => invoke('rtc', { kind, data });
    const me = peer = { pc: new RTCPeerConnection(), dc: null, stream: null, audio: new Audio(), canvas: document.createElement('canvas'), timer: 0 };
    const { pc, canvas } = me;
    try {
      me.stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
      if (peer !== me) { me.stream.getTracks().forEach(t => t.stop()); return; }
      const mic = pc.addTransceiver(me.stream.getAudioTracks()[0], { direction: 'sendrecv' });
      canvas.width = 1280; canvas.height = 720;
      canvas.getContext('2d').fillRect(0, 0, 1280, 720);
      const screen = canvas.captureStream(15).getVideoTracks()[0];
      // Sharp text matters more than smooth movement.
      screen.contentHint = 'text';
      const video = pc.addTransceiver(screen, { direction: 'sendonly' });
      const prefer = (t, kind, mime) => {
        const all = RTCRtpSender.getCapabilities(kind)?.codecs || [];
        t.setCodecPreferences([...all.filter(c => c.mimeType.toLowerCase() === mime), ...all.filter(c => c.mimeType.toLowerCase() !== mime)]);
      };
      prefer(mic, 'audio', 'audio/opus');
      prefer(video, 'video', 'video/h264');
      me.dc = pc.createDataChannel('oai-events');
      me.dc.onopen = () => peer === me && send('open');
      me.dc.onmessage = e => peer === me && send('message', e.data);
      me.dc.onclose = () => peer === me && send('closed');
      pc.onconnectionstatechange = () => { if (peer === me && ['failed', 'closed'].includes(pc.connectionState)) send('closed'); };
      pc.ontrack = e => { me.audio.srcObject = e.streams[0] || new MediaStream([e.track]); me.audio.play().catch(() => {}); };
      const ctx = me.ctx = new AudioContext(), an = ctx.createAnalyser(), data = new Float32Array(512);
      an.fftSize = 512;
      ctx.createMediaStreamSource(me.stream).connect(an);
      // A video track sends nothing for a picture that is never redrawn, so a still screen is redrawn twice a second.
      me.redraw = setInterval(() => { if (me.shown) canvas.getContext('2d').drawImage(me.shown, 0, 0); }, 500);
      me.timer = setInterval(() => { an.getFloatTimeDomainData(data); report(Math.sqrt(data.reduce((n, v) => n + v * v, 0) / 512)); }, 60);
      await pc.setLocalDescription(await pc.createOffer());
      await new Promise(done => {
        if (pc.iceGatheringState === 'complete') return done();
        pc.addEventListener('icegatheringstatechange', () => pc.iceGatheringState === 'complete' && done());
        setTimeout(done, 1400);
      });
      if (peer === me) send('offer', pc.localDescription.sdp);
    } catch (e) {
      if (peer !== me) return;
      endPeer();
      // An empty offer means: use the other connection.
      if (e.name === 'NotAllowedError' || e.name === 'NotFoundError') invoke('mic_failed', { reason: e.name });
      send('offer');
    }
  }
  function endPeer() {
    if (!peer) return;
    const p = peer;
    peer = null;
    clearInterval(p.timer);
    clearInterval(p.redraw);
    p.shown?.close();
    p.stream?.getTracks().forEach(t => t.stop());
    p.audio.srcObject = null;
    p.dc?.close();
    p.pc.close();
    p.ctx?.close();
    report(0);
  }
  const rtc = {
    offer,
    answer: sdp => peer?.pc.setRemoteDescription({ type: 'answer', sdp }).catch(() => invoke('rtc', { kind: 'closed', data: '' })),
    send: text => { if (peer?.dc?.readyState === 'open') peer.dc.send(text); },
    frame: async data => {
      const me = peer;
      if (!me) return;
      const img = await createImageBitmap(new Blob([Uint8Array.from(atob(data), c => c.charCodeAt(0))], { type: 'image/jpeg' }));
      if (peer !== me) return img.close();
      me.shown?.close();
      me.shown = img;
      if (me.canvas.width !== img.width || me.canvas.height !== img.height) { me.canvas.width = img.width; me.canvas.height = img.height; }
      me.canvas.getContext('2d').drawImage(img, 0, 0);
    },
    plain: rate => { endPeer(); live(rate); },
  };

  // ---- Soft chimes: [frequency, milliseconds, loudness] ----
  const CUES = {
    start: [[523.25, 42, .14], [783.99, 52, .12]], end: [[659.25, 38, .12], [493.88, 52, .11]],
    done: [[880, 56, .09]], error: [[311.13, 52, .13], [261.63, 72, .12]],
  };
  let chimes = null;
  function cue(name) {
    if (!CUES[name]) return;
    chimes ??= new AudioContext();
    chimes.resume();
    let at = chimes.currentTime + .01;
    for (const [hz, ms, loud] of CUES[name]) {
      const osc = chimes.createOscillator(), gain = chimes.createGain(), end = at + ms / 1000;
      osc.frequency.value = hz;
      gain.gain.setValueAtTime(0, at);
      gain.gain.linearRampToValueAtTime(loud * .75, at + .008);
      gain.gain.setValueAtTime(loud * .75, end - .008);
      gain.gain.linearRampToValueAtTime(0, end);
      osc.connect(gain).connect(chimes.destination);
      osc.start(at); osc.stop(end);
      at = end + .014;
    }
  }

  function play(data) {
    if (!out) return;
    const raw = Uint8Array.from(atob(data), c => c.charCodeAt(0));
    const pcm = new Int16Array(raw.buffer, 0, raw.length >> 1);
    if (!pcm.length) return;
    const buf = out.ctx.createBuffer(1, pcm.length, 24000);
    const ch = buf.getChannelData(0);
    for (let i = 0; i < pcm.length; i++) ch[i] = pcm[i] / 32768;
    const src = out.ctx.createBufferSource();
    src.buffer = buf;
    src.connect(out.ctx.destination);
    out.at = Math.max(out.at, out.ctx.currentTime + 0.06);
    src.start(out.at);
    out.at += buf.duration;
    const set = out.playing;
    set.add(src);
    src.onended = () => set.delete(src);
  }
  function flush() {
    if (!out) return;
    out.playing.forEach(s => { try { s.stop(); } catch { /* already ended */ } });
    out.playing.clear();
    out.at = 0;
  }
  function endLive() {
    if (!out) return;
    flush();
    out.ctx.close();
    out = null;
  }

  // While Blueski talks, its own voice must not count as the user's.
  let talking = 0;
  function cancelSpeech() { talking++; speechSynthesis.cancel(); invoke('speaking', { on: false }); }
  function speak(text) {
    cancelSpeech();
    const mine = talking;
    const u = new SpeechSynthesisUtterance(text.slice(0, 1200));
    const lang = document.documentElement.dataset.voice || 'en';
    // Only voices installed on this PC: online voices would send the answer away.
    const local = speechSynthesis.getVoices().filter(v => v.localService);
    u.voice = local.find(v => v.lang === lang) || local.find(v => v.lang.startsWith(lang.slice(0, 2))) || local.find(v => v.lang.startsWith('en')) || null;
    if (!u.voice) return;
    invoke('speaking', { on: true });
    // A moment longer, for the echo in the room.
    u.onend = u.onerror = () => setTimeout(() => { if (talking === mine) invoke('speaking', { on: false }); }, 250);
    speechSynthesis.speak(u);
  }
  speechSynthesis.getVoices();

  return { listen, close: () => { close(); endLive(); endPeer(); cancelSpeech(); }, live, rtc, play, flush, endLive: () => { close(); endLive(); endPeer(); }, speak, cue, onLevel: f => onLevel.push(f), get open() { return !!rec || !!peer; } };
})();
