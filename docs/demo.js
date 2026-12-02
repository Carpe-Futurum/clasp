// Made-up demo session for docs/screenshots.sh. Runs inside a copy of index.html.
(async () => {
  const p = new URLSearchParams(location.search);
  applyTheme(p.get('theme') || 'dark');
  const iso = d => new Date(d).toISOString();
  const s3 = '2026-03-17T10:30:00Z';
  state = {
    version: 1, created: iso('2026-03-03T10:00:00Z'),
    settings: { model: 'anthropic', think: true, redact: 'Alex = partner\nSam = daughter', api: { anthropic: { key: '', model: 'claude-opus-5-5', contextTokens: 200000 }, openai: { key: '', model: '', baseUrl: '', contextTokens: 100000 } }, noticeSeen: true },
    caseFile: '## People\nPartner Alex; daughter Sam (9). Manager at work, generally supportive.\n\n## Background\n38, product designer. Grew up working in the family shop, where being useful came first.\n\n## What they want\nSleep through the night; stop working in the evenings; feel less behind.\n\n## Patterns and themes\nRest feels like falling behind. Interpretation: self-worth tied closely to being useful.\n\n## What helps and what does not\nLaptop in the hallway after 8 p.m. worked on two of three evenings.\n\n## Open threads and agreements\nTalk to the manager about the workload.',
    caseFileHistory: [],
    sessions: [
      { n: 1, started: iso('2026-03-03T10:00:00Z'), ended: iso('2026-03-03T11:00:00Z'), note: 'First session. Early waking and a feeling of always being behind. Slowed down when asked what rest feels like. Agreed to notice, without changing anything yet, when the working day actually ends.', messages: [{ role: 'user', content: 'I wake up at four and start planning the day.', ts: iso('2026-03-03T10:05:00Z') }, { role: 'assistant', content: 'That sounds exhausting.', ts: iso('2026-03-03T10:06:00Z') }] },
      { n: 2, started: iso('2026-03-10T10:00:00Z'), ended: iso('2026-03-10T11:00:00Z'), note: 'Tried a laptop curfew on three evenings and slept through on two. Talked about the family shop and where the rule "useful first" comes from. Visible relief when this was named. Follow up: the workload conversation with the manager.', messages: [{ role: 'user', content: 'I left the laptop in the hallway.', ts: iso('2026-03-10T10:05:00Z') }, { role: 'assistant', content: 'How did that feel?', ts: iso('2026-03-10T10:06:00Z') }] },
      { n: 3, started: s3, ended: null, note: '', prep: 'Follow up on the manager conversation.', prepRead: { notes: 2, looked: [] }, messages: [
        { role: 'assistant', content: 'Good to see you again. Last time you were about to talk to your manager about the workload. How did that go?', ts: iso('2026-03-17T10:31:00Z') },
        { role: 'user', content: 'I had the conversation. She actually agreed to move one project. But that evening I felt guilty instead of relieved, and Alex noticed straight away.', ts: iso('2026-03-17T10:33:00Z') },
        { role: 'assistant', content: 'So you got what you asked for, and what arrived was guilt. That sounds a lot like the rule from the shop: being useful first, resting later.\n\nWhat did the guilt say to you that evening?', ts: iso('2026-03-17T10:34:00Z') },
        { role: 'user', content: 'That I let her down. That someone else now has to carry it.', ts: iso('2026-03-17T10:36:00Z') },
        { role: 'assistant', content: "You asked for something reasonable and she said yes. And still a part of you counts it as letting someone down.\n\nI wonder whose voice that is. It does not sound like your manager's.", ts: iso('2026-03-17T10:37:00Z') },
      ] },
    ],
  };
  state.sessions[2].messages.at(-1).ts = new Date().toISOString();  // no 'open since' note in the demo
  document.getElementById('lock')?.remove();
  document.getElementById('notice')?.remove();
  window.fetch = async () => { throw new Error('demo'); };  // no server, no Ollama: nothing leaves the demo
  save = () => Promise.resolve();
  thinkChk.checked = true;
  await loadModels();
  render();
  hideBanner();
  $('saved').textContent = 'saved 10:42';
  if (p.get('notes')) { renderDrawer(); drawer.classList.add('open'); drawer.style.transition = 'none'; }
  document.title = 'ready';
  if (p.has('step')) animate(+p.get('step'));
})();

// docs/demo-gif.sh: the session as it stands after `step` steps of the animation. Each step is one
// frame; demoSteps() also gives how long each frame is shown, in milliseconds.
function demoSteps() {
  const msgs = state.sessions[2].messages, steps = [];
  const words = t => t.split(/(?<=\s)/), chunk = (a, n) => a.flatMap((_, i) => i % n ? [] : [a.slice(0, i + n).join('')]);
  steps.push({ shown: 2, ms: 1800 });
  steps.push({ shown: 2, look: true, ms: 1400 });
  for (const part of chunk(words(msgs[2].content), 3)) steps.push({ shown: 2, look: true, reply: part, ms: 110 });
  steps.push({ shown: 3, look: true, ms: 1600 });
  for (const part of chunk([...msgs[3].content], 3)) steps.push({ shown: 3, look: true, typing: part, ms: 70 });
  steps.push({ shown: 3, look: true, typing: msgs[3].content, ms: 700 });
  steps.push({ shown: 4, look: true, ms: 1200 });
  for (const part of chunk(words(msgs[4].content), 3)) steps.push({ shown: 4, look: true, reply: part, ms: 110 });
  steps.push({ shown: 5, look: true, ms: 4000 });
  return steps;
}
function animate(step) {
  const s = state.sessions[2], all = s.messages, steps = demoSteps(), st = steps[Math.min(step, steps.length - 1)];
  const t0 = Date.now() - 10 * 60e3, at = i => new Date(t0 + i * 60e3).toISOString();
  all.forEach((m, i) => { m.ts = at(i + 1); });
  s.lookups = st.look ? [{ at: new Date(t0 + 2.5 * 60e3).toISOString(), text: 'searched past sessions for "family shop": found in session 2' }] : [];
  s.messages = all.slice(0, st.shown);
  if (st.reply) s.messages.push({ ...all[st.shown], content: st.reply });
  render();
  const input = $('input');
  input.value = st.typing || '';
  input.dispatchEvent(new Event('input'));
  if (st.typing) input.focus();
  document.title = `steps=${steps.length};ms=${steps.map(x => x.ms).join(',')}`;
}
