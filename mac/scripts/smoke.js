// Smoke test, run inside the page by a debug build (scripts/smoke.sh fills in the placeholders).
// Phase "create": makes a new vault. Phase "unlock": opens a copy of it and talks through the UI.
// The body of an async function: its return value is printed by the app.
const PHASE = '__PHASE__', PASSWORD = '__PASSWORD__', AUDIO = '__AUDIO_B64__', OLLAMA_MODEL = '__OLLAMA_MODEL__';
const wait = ms => new Promise(r => setTimeout(r, ms));
const until = async (what, f, ms = 120000) => {
  const t0 = Date.now();
  for (;;) {
    let v; try { v = f(); } catch {}
    if (v) return v;
    if (Date.now() - t0 > ms) throw new Error(`timed out waiting for ${what}`);
    await wait(100);
  }
};
const out = { phase: PHASE, inApp: IN_APP, ollamaBase: OLLAMA };
const log = text => window.webkit?.messageHandlers?.smoke?.postMessage(text);
const step = async (name, f) => {
  const t0 = Date.now();
  log(`${name}…`);
  try { out[name] = { ok: true, value: await f() }; }
  catch (e) { out[name] = { ok: false, error: String(e && e.message || e) }; }
  out[name].ms = Date.now() - t0;
  log(`${name}: ${JSON.stringify(out[name]).slice(0, 300)}`);
};

// The vault has been read (or found missing) once the create fields show or the file is in hand.
await until('the lock screen', () => !$('pw2').hidden || vaultFile);
await step('unlock', async () => {
  if (PHASE === 'create' && $('lock-btn').textContent !== 'Create') throw new Error('expected an empty vault');
  if (PHASE === 'unlock' && $('lock-btn').textContent !== 'Unlock') throw new Error('expected an existing vault');
  if (PHASE === 'unlock') {  // a wrong password first
    $('pw').value = 'not the password';
    $('lock-form').requestSubmit();
    await until('wrong-password message', () => /Wrong password/.test($('lock-msg').textContent));
  }
  $('pw').value = PASSWORD; $('pw2').value = PASSWORD;
  $('lock-form').requestSubmit();
  await until('the app', () => !$('lock'));
  if (document.getElementById('notice-ok')) { $('notice-crisis').value = 'Test crisis line 000'; $('notice-ok').click(); }
  await until('the model menu', () => modelSel.options.length > 0);
  await saveChain;
  return { rev: vaultRev.slice(0, 12), sessions: state.sessions.length, crisis: state.settings.crisisInfo };
});

await step('ollamaModels', async () => {
  const names = [...modelSel.options].map(o => o.value).filter(v => v.startsWith('ollama:'));
  if (!names.length) throw new Error('no Ollama models in the menu');
  return names.length;
});

await step('conflict409', async () => {
  const r = await api('/vault', { method: 'PUT', headers: { 'Content-Type': 'application/json', 'If-Match': '"stale"' }, body: JSON.stringify(vaultFile) });
  if (r.status !== 409) throw new Error(`expected 409, got ${r.status}`);
  return r.status;
});

const ask = async (model, think, prompt, tools = null) => {
  modelSel.value = model;
  let thinking = '', text = '';
  const r = await chatStream([{ role: 'system', content: 'You are a test. Follow the instruction exactly.' }, { role: 'user', content: prompt }],
    think, (t, c) => { thinking += t; text += c; }, tools);
  return { text: text.trim().slice(0, 200), thinking: thinking.length, toolCalls: r.toolCalls.map(c => c.name), native: !!r.native };
};

if (PHASE === 'create') {
  state.settings.api.anthropic.model = 'claude-haiku-5-5';  // cheap for tests
  save(); await saveChain;
  await step('claude', () => ask('anthropic', false, 'Reply with exactly the word: pong'));
  await step('claudeThinking', () => ask('anthropic', true, 'What is 17 * 23? Reply with only the number.'));
  await step('claudeTools', async () => {
    modelSel.value = 'anthropic';
    const msgs = [{ role: 'system', content: 'You can search past sessions with search_sessions. Use it once for "garden", then reply in one short sentence.' },
                  { role: 'user', content: 'Did I ever talk about my garden?' }];
    let content = '', tools = [];
    const r = await runToolLoop(msgs, true, { onDelta: (t, c) => { content = c; }, onTool: x => tools.push(x) });
    if (r.failed) throw r.failed;
    return { reply: (r.content || content).slice(0, 200), toolsUsed: tools.length };
  });
  await step('ollama', () => ask('ollama:' + OLLAMA_MODEL, false, 'Reply with exactly the word: pong'));
  await step('embed', async () => {
    const r = await fetch(`${OLLAMA}/api/embed`, { method: 'POST', body: JSON.stringify({ model: EMBED_MODEL, input: ['a garden'] }) });
    const j = await r.json();
    return j.embeddings?.[0]?.length;
  });
  await step('transcribeFile', async () => {
    const bytes = unb64(AUDIO);
    return await speechToText(new Blob([bytes], { type: 'audio/mp4' }));
  });
  await step('transcribeRecorder', async () => {
    // The same path as the microphone: MediaRecorder in this web view, fragmented MP4, sent while recording.
    const ac = new AudioContext();
    const buf = await ac.decodeAudioData(unb64(AUDIO).buffer);
    const dest = ac.createMediaStreamDestination(), src = ac.createBufferSource();
    src.buffer = buf; src.connect(dest);
    const rec = new MediaRecorder(dest.stream, { mimeType: 'audio/mp4' }), chunks = [];
    let live = '';
    rec.ondataavailable = async e => {
      if (e.data.size) chunks.push(e.data);
      if (rec.state === 'recording' && !live) live = await speechToText(new Blob(chunks, { type: rec.mimeType })).catch(e => 'ERR ' + e.message);
    };
    const stopped = new Promise(r => rec.onstop = r);
    rec.start(1000); src.start();
    await new Promise(r => src.onended = r);
    await wait(300); rec.stop(); await stopped; ac.close();
    const text = await speechToText(new Blob(chunks, { type: rec.mimeType }));
    return { mime: rec.mimeType, live: live.slice(0, 80), text };
  });
} else {
  await step('session', async () => {
    modelSel.value = 'anthropic'; modelSel.onchange();
    await until('the start button', () => $('start-btn'));
    $('start-btn').click();
    await until('the greeting', () => openSession() && !busy && !$('input').disabled && openSession().messages.some(m => m.role === 'assistant'), 180000);
    $('input').value = 'Hello, this is a short test. Please reply with one short sentence.';
    $('send').click();
    await until('a reply', () => { const s = openSession(); const m = s.messages[s.messages.length - 1]; return !busy && m.role === 'assistant' && m.content; }, 180000);
    await saveChain;
    const s = openSession();
    return { messages: s.messages.length, greeting: s.messages[0].content.slice(0, 120), reply: s.messages.at(-1).content.slice(0, 200), prep: !!s.prep };
  });
  await step('lockReload', async () => { await saveChain; return pendingSaves; });
}
return out;
