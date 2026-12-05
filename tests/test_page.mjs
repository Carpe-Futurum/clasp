// Tests for the pure logic in index.html (name filter, token estimate, markdown
// escaping). Loads the page script with a stand-in DOM: node tests/test_page.mjs
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const html = readFileSync(new URL('../index.html', import.meta.url), 'utf8');
const script = html.slice(html.indexOf('<script>') + '<script>'.length, html.lastIndexOf('</script>'));

// Anything the script touches at load time resolves to this inert stand-in.
const stub = new Proxy(function () {}, {
  get: (_, k) => (k === Symbol.toPrimitive ? () => '' : k === 'then' ? undefined : stub),
  apply: () => stub,
  set: () => true,
});
// The model menu is the one element the prompt builder reads, so it holds a real value.
let modelValue = 'anthropic';
const modelSel = new Proxy(function () {}, {
  get: (_, k) => (k === 'value' ? modelValue : k === Symbol.toPrimitive ? () => '' : k === 'then' ? undefined : stub),
  set: (_, k, v) => { if (k === 'value') modelValue = v; return true; },
  apply: () => stub,
});
const document = new Proxy(stub, { get: (_, k) => (k === 'getElementById' ? id => (id === 'model-select' ? modelSel : stub) : stub) });
const ctx = vm.createContext({
  document, localStorage: stub, location: { hash: '', pathname: '/' }, history: stub,
  addEventListener: () => {}, fetch: () => new Promise(() => {}), setTimeout: () => 0, clearTimeout: () => {},
  crypto: globalThis.crypto, TextEncoder, TextDecoder, URL, console, btoa, atob,
});
vm.runInContext(script + `
;globalThis.T = { redact, redactRules, privacyNote, toks, cpt, formatMarkdown, words, hostOf,
  recallBlock, recalledSessions, buildMessages, transcript, searchSessions, runMemoryTool, toProvider, excerpts, CLAIM_RE, passages, packVec, unpackVec, cosine, nearest, passageText, parseSections, joinSections, applySectionUpdates, isSectioned, CASE_SECTIONS, consolidatePrompt, notesPrompt, prepPrompt, parseNotes, addFact, facts, factsBlock, styles, stylesBlock, sectionName, secWords, CLASP_PROMPT, MEMORY_TOOLS, READ_TOOLS, entryDoc, newEntries, notesJournal, journalTree,
  setEmbed: f => { embed = f; }, isCloud, safeCut, gist, mayBeLookup, LOOKUP_RE, prepMaterial, clip,
  setRedact: text => { state = { settings: { redact: text } }; },
  setState: st => { state = st; } };`, ctx);
const T = ctx.T;

const filter = (rules, text) => { T.setRedact(rules); return T.redact(text, T.redactRules()); };
const RULES = 'Alex = partner\nSam = daughter\nSamuel = son\nŁukasz = brother\nO\'Neil = [surname]';

// whole words only, any capitalisation, longer names untouched
assert.equal(filter(RULES, 'I saw alex and ALEX, not Alexander.'), 'I saw partner and partner, not Alexander.');
assert.equal(filter(RULES, 'Sam and Samuel and Samantha'), 'Daughter and son and Samantha');
// possessives, punctuation, sentence starts, quotes
assert.equal(filter(RULES, "It was Alex's idea. Alex agreed."), "It was partner's idea. Partner agreed.");
assert.equal(filter(RULES, 'She said: "Sam, come here" (Sam did).'), 'She said: "Daughter, come here" (daughter did).');
// non-ASCII names and names with regex characters
assert.equal(filter(RULES, 'Łukasz called; Łukaszek did not.'), 'Brother called; Łukaszek did not.');
assert.equal(filter(RULES, "Mr O'Neil left."), 'Mr [surname] left.');
// replacement text is used literally
assert.equal(filter('Kim = $1 & $&', 'Kim'), '$1 & $&');
// comments, blanks and malformed lines are ignored
T.setRedact('# note\n\nnot a rule\nKim = friend\n= nothing');
assert.equal(T.redactRules().length, 1);
assert.equal(filter('', 'Alex stays'), 'Alex stays');
assert.equal(T.privacyNote(T.redactRules()), '');
T.setRedact(RULES);
assert.match(T.privacyNote(T.redactRules()), /real names were replaced/);

// token estimate: CJK characters count for more than Latin ones
assert.equal(T.toks(''), 0);
assert.ok(T.toks('a'.repeat(320)) === 100);
assert.ok(T.toks('漢'.repeat(100)) >= 100);
assert.ok(T.cpt('漢字'.repeat(50)) < 1 && T.cpt('hello world '.repeat(40)) > 3);

// model output can never become markup
const md = T.formatMarkdown('<script>alert(1)</script> **bold** `<b>` [x](javascript:alert(1)) [ok](https://example.com/"onmouseover="x)');
assert.ok(!md.includes('<script') && !md.includes('<b>'));
assert.ok(md.includes('<strong>bold</strong>'));
assert.ok(!md.includes('href="javascript'));
assert.ok(md.includes('href="https://example.com/&quot;onmouseover=&quot;x"'));
assert.ok(T.formatMarkdown('```\n<img src=x onerror=alert(1)>\n```').includes('&lt;img'));
// a link says where it goes: full address on hover, the site after the text unless the text names it
assert.ok(T.formatMarkdown('[a helpline](https://www.example.org/help)').includes('title="https://www.example.org/help"'));
assert.ok(T.formatMarkdown('[a helpline](https://www.example.org/help)').includes('<span class="link-host">(www.example.org)</span>'));
assert.ok(!T.formatMarkdown('[example.org/help](https://www.example.org/help)').includes('link-host'));
// the page runs only its own script: the policy names its exact hash (node scripts/update-csp.mjs)
{
  const { createHash } = await import('node:crypto');
  const want = "'sha256-" + createHash('sha256').update(script).digest('base64') + "'";
  assert.ok(html.includes(`script-src ${want};`), 'script hash in the Content-Security-Policy is stale: run node scripts/update-csp.mjs');
  assert.ok(!/script-src[^;]*unsafe-inline/.test(html));
}

assert.equal(T.words('  one two\nthree '), 3);
assert.equal(T.hostOf('https://openrouter.ai/api/v1'), 'openrouter.ai');
assert.equal(T.hostOf('nonsense'), 'external API');


// brought-back sessions: verbatim when they fit, middle dropped when they don't
const sess = (n, words, ended = true) => ({
  n, started: `2026-11-0${n}T10:00:00Z`, ended: ended ? `2026-11-0${n}T11:00:00Z` : null, note: `note ${n}`,
  messages: [{ role: 'user', content: `start-${n} ` + 'word '.repeat(words) + `end-${n}` }, { role: 'assistant', content: `reply-${n}` }],
});
const short = sess(1, 50), long = sess(2, 5000);
let r = T.recallBlock([short, long], 1e6);
assert.equal(r.trimmed.size, 0);
assert.ok(r.text.includes(T.transcript(short)) && r.text.includes(T.transcript(long)));
assert.ok(r.text.indexOf('## Session 1') < r.text.indexOf('## Session 2'));
r = T.recallBlock([short, long], 8000);
assert.deepEqual([...r.trimmed], [2]);
assert.ok(r.text.includes(T.transcript(short)), 'the short session stays whole');
assert.ok(r.text.includes('start-2') && r.text.includes('reply-2') && r.text.includes('middle of this session omitted'));
assert.ok(r.text.length < 8000 + 600);
r = T.recallBlock([long], 500);
assert.ok(r.trimmed.has(2) && r.text.includes('did not fit') && !r.text.includes('start-2'));

// buildMessages: brought-back sessions are in the prompt, the previous session only once
const api = { anthropic: { key: '', model: 'm', contextTokens: 200000 }, openai: { contextTokens: 100000 } };
const open = { ...sess(4, 10, false), recalled: [1, 3, 9, 4] };
T.setState({ settings: { api, redact: '' }, caseFile: 'cf', sessions: [sess(1, 20), sess(2, 20), sess(3, 20), open] });
assert.deepEqual(T.recalledSessions(open).map(x => x.n), [1, 3], 'unknown and unfinished sessions are ignored');
let sys = T.buildMessages(open, null)[0].content;
assert.ok(sys.includes('# Earlier sessions, word for word') && sys.includes('start-1') && sys.includes('start-3'));
assert.ok(!sys.includes('start-2'), 'not brought back, not the previous session');
assert.equal(sys.split('start-3').length - 1, 1, 'the previous session is not repeated');
assert.ok(sys.indexOf('# Transcript of the previous session') < sys.indexOf('# Earlier sessions'), 'stable parts first, for the prompt cache');
open.recalled = [];
sys = T.buildMessages(open, null)[0].content;
assert.ok(!sys.includes('# Earlier sessions, word for word') && sys.includes('# Transcript of the previous session') && !sys.includes('start-1'));

// Clasp sees one line per past session, its tools, and a log of what it really looked up
const st = { settings: { api, redact: '' }, caseFile: '', sessions: [sess(1, 20), sess(2, 20), sess(3, 20)] };
T.setState(st);
sys = T.buildMessages({ ...sess(4, 5, false) }, null)[0].content;
assert.ok(sys.includes('# Every past session, in one line') && sys.includes('- Session 1,') && sys.includes('note 1'));
assert.ok(sys.includes('search_sessions') && sys.includes('None so far. You have not looked anything up'));
assert.ok(!sys.includes('[look up: session 3]'), 'tool models get no marker instructions');
sys = T.buildMessages({ ...sess(4, 5, false), lookups: [{ at: '2026-11-26T10:00:00Z', text: 'read session 2' }] }, null)[0].content;
assert.match(sys, /- \d\d:\d\d: you read session 2\nThat is all of them/);
assert.ok(sys.indexOf('# Your look-ups') > sys.indexOf('# Every past session') && sys.indexOf('# Your look-ups') < sys.indexOf('# Now'));
st.settings.toolless = { anthropic: true };
sys = T.buildMessages({ ...sess(4, 5, false) }, null)[0].content;
assert.ok(sys.includes('[look up: session 3]'), 'models without tools get the marker instructions');
delete st.settings.toolless;

// look-up markers: whole sessions or quoted words, any quote style; anything else is not one
const lk = t => Array.from((t.match(T.LOOKUP_RE) || []).slice(1, 3));
assert.deepEqual(lk('[look up: session 3]'), ['3', undefined]);
assert.deepEqual(lk(' [Look up: Session #12] '), ['12', undefined]);
assert.deepEqual(lk('[look up: "weekend plan"]'), [undefined, 'weekend plan']);
assert.deepEqual(lk('[lookup: “weekend plan”]'), [undefined, 'weekend plan']);
assert.deepEqual(lk(`[look up: "sister's wedding"]`), [undefined, "sister's wedding"]);
assert.deepEqual(lk(`[look up: 'sister's wedding']`), [undefined, "sister's wedding"]);
assert.equal(lk('[look up: weekend plan]')[0], undefined);
assert.equal(('[look up: weekend plan]'.match(T.LOOKUP_RE) || [])[3], 'weekend plan');
assert.deepEqual(lk('I remember the [garden] thing.'), []);
// while streaming, a reply that may become a marker is held back; ordinary text is not
assert.ok(T.mayBeLookup('[') && T.mayBeLookup('[look u') && T.mayBeLookup('<think>hm</think>\n[look up: s'));
assert.ok(!T.mayBeLookup('') && !T.mayBeLookup('That sounds hard.') && !T.mayBeLookup('[laughs] yes'));

// search: every word must appear, an exact phrase ranks first, filtered names match their role word
const said = (n, text) => ({ n, started: `2026-11-0${n}T10:00:00Z`, ended: 'x', note: '', messages: [{ role: 'user', content: text }] });
const past = [said(1, 'We agreed on a weekend plan. Plans help.'), said(2, 'The plan for the weekend fell through.'), said(3, 'Alex and I talked about money.')];
assert.deepEqual(Array.from(T.searchSessions(past, 'weekend plan', []), x => x.n), [1, 2]);
assert.deepEqual(Array.from(T.searchSessions(past, 'weekend money', []), x => x.n), []);
assert.deepEqual(Array.from(T.searchSessions(past, 'partner', (T.setRedact('Kim = partner'), T.redactRules())), x => x.n), []);
T.setRedact('Alex = partner');
assert.deepEqual(Array.from(T.searchSessions(past, 'partner money', T.redactRules()), x => x.n), [3]);
assert.equal(T.searchSessions(past, '  ', []).length, 0);
// the memory tools: results for the model, a line for you, a log entry, read_session brings it back
const ses = { n: 4, recalled: [] };
let x = await T.runMemoryTool('search_sessions', { query: 'weekend plan' }, { s: ses, done: past, rules: [] });
assert.ok(x.result.includes('## Session 1,') && x.result.includes('## Session 2,') && x.result.includes('weekend plan'));
assert.equal(x.note, 'searched past sessions for "weekend plan": found in session 1 and 2');
x = await T.runMemoryTool('search_sessions', { query: 'holiday' }, { s: ses, done: past, rules: [] });
assert.ok(x.result.includes('Nothing in the past sessions matches') && x.note.endsWith('nothing found') && !x.error);
x = await T.runMemoryTool('read_session', { session: 3 }, { s: ses, done: past, rules: T.redactRules() });
assert.ok(x.result.includes('Partner and I talked about money') && !x.result.includes('Alex'), 'filtered names in results');
assert.deepEqual(Array.from(ses.recalled), [3]);
x = await T.runMemoryTool('read_session', { session: 9 }, { s: ses, done: past, rules: [] });
assert.ok(x.error && x.result.includes('numbered 1 to 3'));
x = await T.runMemoryTool('read_notes', { sessions: [1, 2, 99] }, { s: ses, done: [sess(1, 2), sess(2, 2)], rules: [] });
assert.ok(x.result.includes('note 1') && x.result.includes('note 2') && x.note === 'read its notes from session 1 and 2');
x = await T.runMemoryTool('rm_rf', {}, { s: ses, done: past, rules: [] });
assert.ok(x.error);
assert.equal(ses.lookups.length, 6);
assert.ok((await T.runMemoryTool('read_session', { session: 1 }, { s: null, done: past, rules: [] })).result.includes('weekend plan'), 'no session: no log');
// excerpts are short and centred on the match
const ex = T.excerpts('a '.repeat(500) + 'we called it the weekend plan then ' + 'b '.repeat(500), 'weekend plan');
assert.equal(ex.length, 1);
assert.ok(ex[0].includes('weekend plan') && ex[0].length < 500 && ex[0].startsWith('…'));

// one conversation, three provider shapes; Anthropic blocks go back untouched, text is filtered
const conv = [{ role: 'system', content: 'sys' }, { role: 'user', content: 'Alex said hi' },
  { role: 'assistant', content: 'Let me look.', toolCalls: [{ id: 't1', name: 'read_session', input: { session: 2 } }], native: [{ type: 'thinking', thinking: '', signature: 'sig' }, { type: 'tool_use', id: 't1', name: 'read_session', input: { session: 2 } }] },
  { role: 'tool', results: [{ id: 't1', name: 'read_session', content: 'Alex was there', error: false }] }];
const rules = T.redactRules();
let pm = JSON.parse(JSON.stringify(T.toProvider(conv, 'anthropic', rules)));
assert.deepEqual(pm[0], { role: 'user', content: 'Partner said hi' });
assert.equal(pm[1].content[0].signature, 'sig');
assert.deepEqual(pm[2], { role: 'user', content: [{ type: 'tool_result', tool_use_id: 't1', content: 'Partner was there' }] });
pm = JSON.parse(JSON.stringify(T.toProvider(conv, 'openai', rules)));
assert.deepEqual(pm[1].tool_calls[0], { id: 't1', type: 'function', function: { name: 'read_session', arguments: '{"session":2}' } });
assert.deepEqual(pm[2], { role: 'tool', tool_call_id: 't1', content: 'Partner was there' });
pm = JSON.parse(JSON.stringify(T.toProvider(conv, 'ollama', [])));
assert.deepEqual(pm[1].tool_calls[0], { function: { name: 'read_session', arguments: { session: 2 } } });
assert.deepEqual(pm[2], { role: 'tool', tool_name: 'read_session', content: 'Alex was there' });

// preparation: reads the case file, the newest notes that fit, the last transcript and rereads, all bounded
const longNote = n => ({ ...sess(n, 10), note: `note-${n} ` + 'detail '.repeat(700) });
const many = Array.from({ length: 8 }, (_, i) => longNote(i + 1));
many[7] = { ...many[7], messages: [{ role: 'user', content: 'last-begin ' + 'talk '.repeat(20000) + 'last-end' }] };
let mat = T.prepMaterial('CF-TEXT', many, [many[2], many[7]]);
assert.ok(mat.startsWith('# Case file\nCF-TEXT'));
assert.ok(mat.includes('note-8') && mat.includes('note-7') && !mat.includes('note-1 '), 'newest notes first, oldest dropped');
assert.match(mat, /the \d+ oldest are left out/);
assert.ok(mat.indexOf('note-7') < mat.indexOf('note-8'), 'kept notes stay in date order');
assert.ok(mat.includes('last-begin') && mat.includes('last-end') && mat.includes('middle omitted'));
assert.equal(mat.split('last-begin').length - 1, 1, 'the last session is not reread twice');
assert.ok(mat.includes('# Session 3, ') && mat.includes(', reread'));
assert.ok(T.toks(mat) < 4000 + 4000 + 3000 + 500, 'bounded: ' + T.toks(mat));
mat = T.prepMaterial('', [sess(1, 5)], []);
assert.ok(mat.includes('(empty)') && mat.includes('note 1') && !mat.includes('left out'));
assert.equal(T.clip('abc', 10), 'abc');

// the preparation goes into every turn of its session, near the top
T.setState({ settings: { api, redact: '' }, caseFile: 'cf', sessions: [sess(1, 5), { ...sess(2, 5, false), prep: 'PREP-NOTE check in on sleep' }] });
sys = T.buildMessages({ ...sess(2, 5, false), prep: 'PREP-NOTE check in on sleep' }, null)[0].content;
assert.ok(sys.includes('# Your preparation for this session') && sys.includes('PREP-NOTE'));
assert.ok(sys.indexOf('PREP-NOTE') < sys.indexOf('# Your notes from '));

// claimed look-ups are recognised; plain mentions of notes or memory are not
for (const c of ['I checked back to our first session.', "I've looked it up: you said nine.", 'I went back to session 2.', 'I reread our last session.', 'I searched our sessions.', 'Ik heb het nagekeken in sessie 1.'])
  assert.ok(T.CLAIM_RE.test(c), c);
for (const c of ['My notes say you agreed to nine.', 'You checked your email late.', 'I remember you said that.', 'Would you like me to look it up?', 'I can read it now if you like.'])
  assert.ok(!T.CLAIM_RE.test(c), c);

// search by meaning: passages, compact vectors, nearest passages, and the tool combining both
const talk = { n: 7, started: '2026-11-07T10:00:00Z', ended: 'x', note: '', messages: [
  { role: 'user', content: 'Short one.' }, { role: 'assistant', content: 'Go on.' },
  { role: 'user', content: 'x'.repeat(2000) }, { role: 'assistant', content: 'I hear you.' }] };
const ps = T.passages(talk);
assert.equal(ps[0].text, 'Person: Short one.\nClasp: Go on.');
assert.ok(ps.filter(p => p.a === 2).length >= 2 && ps.every(p => p.text.length <= 900), 'a long turn is split');
assert.equal(T.passageText(talk, ps[1]), ps[1].text);
const v = [3, 4, 0, -1];
assert.ok(Math.abs(T.cosine(T.unpackVec(T.packVec(v)), v) - 1) < 0.01, 'packing keeps the direction');
assert.ok(T.packVec(new Array(768).fill(0.1)).length < 1100, 'about 1 KB per passage');
const idx = { sessions: { 1: [{ a: 0, b: 0, v: T.packVec([1, 0, 0]) }], 2: [{ a: 0, b: 0, v: T.packVec([0.9, 0.3, 0]) }], 3: [{ a: 0, b: 0, v: T.packVec([0, 0, 1]) }] } };
const three = [1, 2, 3].map(n => ({ n, started: '2026-11-0' + n + 'T10:00:00Z', ended: 'x', note: '', messages: [{ role: 'user', content: 'text ' + n }] }));
assert.deepEqual(Array.from(T.nearest(idx, [1, 0, 0], three), h => h.s.n), [1, 2], 'only passages close to the best');
assert.equal(T.nearest(idx, [-1, 0, 0], three).length, 0, 'nothing close: nothing');
T.setState({ settings: { api, redact: '' }, caseFile: '', sessions: three, index: idx });
T.setEmbed(async () => [[1, 0.05, 0]]);
x = await T.runMemoryTool('search_sessions', { query: 'my dad' }, { s: null, done: three, rules: [] });
assert.ok(x.result.includes('## Session 1,') && x.result.includes('close in meaning') && x.result.includes('text 1'));
assert.ok(!x.result.includes('## Session 3,'));
x = await T.runMemoryTool('search_sessions', { query: 'text 3' }, { s: null, done: three, rules: [] });
assert.ok(x.result.indexOf('## Session 3, ') < x.result.indexOf('## Session 1,') && !x.result.split('## Session 3,')[1].split('\n')[0].includes('close in meaning'), 'exact words first');
T.setEmbed(async () => { throw new Error('no Ollama'); });
x = await T.runMemoryTool('search_sessions', { query: 'text 2' }, { s: null, done: three, rules: [] });
assert.ok(x.result.includes('## Session 2,'), 'without Ollama: words only');

// case file sections: parse, join in fixed order, update only what changed
const cf = '## People\nPartner, daughter (9).\n\n## Risk and safety\nNone noted.\n\n## Open threads\nEmail cut-off.';
let sec = T.parseSections(cf).sections;
assert.equal(sec['People'], 'Partner, daughter (9).');
assert.equal(sec['Open threads and agreements'], 'Email cut-off.', 'a shortened heading still finds its section');
assert.ok(T.isSectioned(cf) && !T.isSectioned('Added after session 1: something.'));
let up = T.applySectionUpdates(cf, '## Open threads and agreements\nEmail cut-off holding.\n## background\nGrew up above the family shop.');
assert.deepEqual(Array.from(up.changed), ['Open threads and agreements', 'Background']);
assert.equal(up.text, '## People\nPartner, daughter (9).\n\n## Background\nGrew up above the family shop.\n\n## Risk and safety\nNone noted.\n\n## Open threads and agreements\nEmail cut-off holding.');
// a model saying "nothing" or "no change" under a heading never wipes the section
for (const body of ['Nothing.', 'None', 'No change.', '(none)', 'Unchanged', '']) {
  const r = T.applySectionUpdates(cf, `## Risk and safety\n${body}`);
  assert.ok(r.text.includes('## Risk and safety\nNone noted.'), `"${body}" keeps the section`);
  assert.deepEqual(Array.from(r.changed), []);
}
assert.deepEqual(Array.from(T.applySectionUpdates(cf, '## People\nPartner, daughter (9).').changed), [], 'the same text is no change');
// an inexact heading finds its section only when it fits one; never the wrong one
assert.equal(T.sectionName('What helps'), 'What helps and what does not');
assert.equal(T.sectionName("What helps and what doesn't"), 'What helps and what does not');
assert.equal(T.sectionName('What they want:'), 'What they want');
assert.equal(T.sectionName('What matters'), null);
assert.equal(T.sectionName('Risk'), 'Risk and safety');
assert.equal(T.sectionName('Patterns'), 'Patterns and themes');
const np = T.notesPrompt({ w: 120 });
assert.ok(np.includes('### SESSION NOTE') && np.includes('### CASE FILE UPDATES') && np.includes('### KEY FACTS') && np.includes('What helps and what does not') && np.includes('at most 120 words'));
const cp = T.notesPrompt({ w: 500, partial: true });
assert.ok(!cp.includes('### SESSION NOTE') && cp.includes('### KEY FACTS') && cp.includes('at most 500 words') && cp.includes('Output exactly three sections') && cp.includes('### HOW THEY WANT YOU TO TALK'));
assert.ok(T.consolidatePrompt(500).includes('Open threads and agreements') && T.consolidatePrompt(500).includes('at most 500 words'));
assert.ok(T.prepPrompt(300).includes('at most 300 words'));

// Clasp never presents itself as a therapist; older case files keep their wishes section
assert.ok(T.CLASP_PROMPT.includes('You are not a therapist') && !/You are the [a-z ]*therapist/i.test(T.CLASP_PROMPT));
for (const p of [T.consolidatePrompt(120), T.notesPrompt(), T.notesPrompt({ partial: true }), T.prepPrompt(120)]) assert.ok(!/psychotherapist|therapist/i.test(p));
assert.equal(T.parseSections('## What the client wants\nSleep better.').sections['What they want'], 'Sleep better.');
assert.ok(T.transcript(talk, 'You').startsWith('You: Short one.\n\nClasp: Go on.'));

// journal entries: searched with the sessions, read in the preparation, brought into a session
const s1 = { n: 1, started: '2026-11-02T10:00:00Z', ended: '2026-11-02T11:00:00Z', note: 'n1', messages: [{ role: 'user', content: 'We talked about the garden.' }] };
const oldEntry = { id: 'a1', at: '2026-11-01T08:00:00Z', text: 'Before anything: the garden again.' };
const newEntry = { id: 'b2', at: '2026-11-05T21:00:00Z', text: 'Could not sleep. Thinking about the garden and my father.' };
T.setState({ settings: { api, redact: '' }, caseFile: '', sessions: [s1], entries: [oldEntry, newEntry] });
x = await T.runMemoryTool('search_sessions', { query: 'garden' }, { s: null, done: [s1], rules: [] });
assert.ok(x.result.includes('## Session 1,') && x.result.includes('## Journal entry, Thu, 5 Nov 2026') && x.result.includes('## Journal entry, Sun, 1 Nov 2026'));
assert.equal(x.note, 'searched past sessions and entries for "garden": found in session 1, your entry of Thu, 5 Nov 2026, your entry of Sun, 1 Nov 2026');
x = await T.runMemoryTool('search_sessions', { query: 'father' }, { s: null, done: [s1], rules: [] });
assert.ok(x.result.includes('Journal entry') && !x.result.includes('## Session 1,'));
const nw = T.newEntries([oldEntry, newEntry], s1);
assert.ok(nw.includes('since the last session') && nw.includes('Could not sleep') && !nw.includes('Before anything'), 'only entries after the last session');
assert.ok(T.newEntries([oldEntry], null).includes('since they started'), 'before the first session: all of them');
assert.equal(T.newEntries([oldEntry], s1), '');
const lots = Array.from({ length: 200 }, (_, i) => ({ id: 'm' + i, at: '2026-11-1' + (i % 9) + 'T10:00:00Z', text: 'word '.repeat(150) + i }));
assert.ok(T.toks(T.newEntries(lots, s1)) < 15200 && T.newEntries(lots, s1).includes('oldest are left out'), 'bounded (roomy model)');
modelValue = 'ollama:qwen3:8b';
assert.ok(T.toks(T.newEntries(lots, s1)) < 3200 && T.newEntries(lots, s1).includes('oldest are left out'), 'bounded (local model)');
modelValue = 'anthropic';
assert.ok(T.prepMaterial('cf', [s1], [], [oldEntry, newEntry]).includes('Could not sleep'));
sys = T.buildMessages({ n: 2, started: '2026-11-06T10:00:00Z', ended: null, messages: [], entriesIn: ['b2'] }, null)[0].content;
assert.ok(sys.includes('# Journal\nThe person has written 2 journal entries on their own, the latest on Thu, 5 Nov 2026'));
assert.ok(sys.includes('# Journal entries brought into this session') && sys.includes('Could not sleep') && !sys.includes('Before anything'));
assert.ok(sys.indexOf('# Journal entries brought') < sys.indexOf('# Your look-ups'));
assert.equal(T.entryDoc(newEntry).n, 'eb2');
// entries since the last session are in the session itself, word for word, not only in the preparation
sys = T.buildMessages({ n: 2, started: '2026-11-06T10:00:00Z', ended: null, messages: [] }, null)[0].content;
assert.ok(sys.includes('# Journal entries since the last session') && sys.includes('Could not sleep') && !sys.includes('Before anything'));
assert.ok(T.CLASP_PROMPT.includes('the ones written since the last session are below, word for word'));
// and the notes after a session read them, so the case file learns from the journal
const s2 = { n: 2, started: '2026-11-06T10:00:00Z', ended: null, messages: [], entriesIn: ['a1'] };
T.setState({ settings: { api, redact: '' }, caseFile: '', sessions: [s1, s2], entries: [oldEntry, newEntry] });
const nj = T.notesJournal(s2);
assert.ok(nj.includes('# Journal entries since the last session') && nj.includes('Could not sleep'), 'new entries');
assert.ok(nj.includes('# Journal entries brought into this session') && nj.includes('Before anything'), 'older entry brought in');
assert.equal(T.notesJournal({ ...s2, entriesIn: [] }).includes('Before anything'), false);
assert.ok(T.notesPrompt().includes('goes into the case file just like something said in a session'));

// the journal tree beside the Write screen: newest first, by year and month
const jt = T.journalTree([oldEntry, newEntry, { id: 'c3', at: '2025-12-30T09:00:00Z', text: 'Last year.' }, { id: 'd4', at: '2026-10-03T09:00:00Z', text: 'October.' }]);
assert.equal(JSON.stringify(jt.map(y => [y.year, y.months.map(m => [m.month, m.items.map(e => e.id)])])),
  JSON.stringify([[2026, [['November', ['b2', 'a1']], ['October', ['d4']]]], [2025, [['December', ['c3']]]]]));
assert.equal(T.journalTree([]).length, 0);

// security review fixes (Dec 2026)
// Ollama cloud models are not local
assert.equal(T.isCloud({ name: 'gpt-oss:120b-cloud' }), true);
assert.equal(T.isCloud({ name: 'deepseek-v3.1:cloud' }), true);
assert.equal(T.isCloud({ name: 'some-model:latest', remote_host: 'https://ollama.com:443' }), true);
assert.equal(T.isCloud({ name: 'qwen3:8b' }), false);
// longest name first, one pass: no surname leaks, a replacement is never replaced again
assert.equal(filter('Anna = partner\nAnna de Vries = colleague', 'Then Anna de Vries met Anna.'), 'Then colleague met partner.');
assert.equal(filter('Sam = Alex\nAlex = partner', 'Sam and Alex'), 'Alex and partner');
// one Unicode form: precomposed and decomposed names match each other
assert.equal(filter('Zoë = friend', 'and Zoë came'), 'and friend came');
assert.equal(filter('Zoë = friend', 'and Zoë came'), 'and friend came');
// a cut for length never splits a filtered name, so no fragment gets past the filter
{
  T.setRedact('Alexander = partner\nAnna de Vries = colleague');
  const rules = T.redactRules();
  const long = 'x'.repeat(37) + ' Alexander ' + 'y'.repeat(300) + ' Anna de Vries ' + 'z'.repeat(48);
  const out = T.redact(T.clip(long, 100), rules);
  assert.doesNotMatch(out, /Alex|Anna|Vries/);
  const note = Array(28).fill('w').join(' ') + ' Anna de Vries said so';
  assert.doesNotMatch(T.redact(T.gist(note), rules), /Anna|Vries/);
  assert.equal(T.safeCut('ab Alexander', 6), 3);
  modelValue = 'ollama:qwen3:8b';           // a local model: nothing leaves, cuts stay put
  assert.equal(T.safeCut('ab Alexander', 6), 6);
  modelValue = 'anthropic';
}

// key facts: Clasp adds and sets aside, never rewrites; all of them are in every prompt
{
  const live = { n: 3, started: '2026-11-10T10:00:00Z', ended: null, messages: [{ role: 'user', content: 'My father died last spring.', ts: '2026-11-10T10:01:00Z' }] };
  const notes = Array.from({ length: 12 }, (_, i) => ({ n: i + 1, started: `2026-10-${String(i + 10).padStart(2, '0')}T10:00:00Z`, ended: `2026-10-${String(i + 10).padStart(2, '0')}T11:00:00Z`, note: `note ${i + 1}`, messages: [{ role: 'user', content: 'x' }] }));
  const st = { settings: { api, redact: '' }, caseFile: '', sessions: [...notes.map(x => ({ ...x, n: x.n })), { ...live, n: 13 }], entries: [] };
  T.setState(st);
  const done = st.sessions.filter(x => x.ended);
  let r = await T.runMemoryTool('remember', { fact: 'Father died in spring 2026; they were not on speaking terms.' }, { s: st.sessions.at(-1), done, rules: [] });
  assert.equal(r.error, false); assert.ok(r.factId && /^noted: Father died/.test(r.note));
  r = await T.runMemoryTool('remember', { fact: 'father died in spring 2026, they were not on speaking terms' }, { s: st.sessions.at(-1), done, rules: [] });
  assert.equal(r.error, true, 'the same fact twice is not kept twice');
  T.addFact('Has a daughter, Sam (9).', 'you');
  assert.equal(T.facts().length, 2);
  let sys = T.buildMessages(st.sessions.at(-1), null)[0].content;
  assert.ok(sys.includes('# Key facts about this person') && sys.includes('1. Father died') && sys.includes('2. Has a daughter'));
  assert.ok(sys.indexOf('# Key facts') < sys.indexOf('# Your notes'), 'key facts come before the notes');
  assert.ok(sys.includes('# Your notes from every past session') && sys.includes('note 1\n'), 'a roomy model gets every note that fits');
  modelValue = 'ollama:qwen3:8b';
  sys = T.buildMessages(st.sessions.at(-1), null)[0].content;
  const notesPart = sys.slice(sys.indexOf('# Your notes'), sys.indexOf('# Every past session'));
  assert.ok(notesPart.startsWith('# Your notes from the 3 most recent sessions') && !notesPart.includes('note 9\n') && notesPart.includes('note 12'), 'a local model gets the last three');
  assert.equal(T.secWords(), 120);
  modelValue = 'anthropic';
  assert.equal(T.secWords(), 500);
  r = await T.runMemoryTool('forget', { fact: 1 }, { s: st.sessions.at(-1), done, rules: [] });
  assert.equal(r.error, false);
  assert.deepEqual(Array.from(T.facts(), f => f.text), ['Has a daughter, Sam (9).']);
  assert.equal(st.facts.length, 2, 'a fact set aside is kept');
  assert.equal((await T.runMemoryTool('forget', { fact: 7 }, { s: null, done, rules: [] })).error, true);
  // the preparation only reads; the session can also remember and forget
  assert.deepEqual(Array.from(T.READ_TOOLS, t => t.name), ['search_sessions', 'read_session', 'read_notes']);
  assert.deepEqual(Array.from(T.MEMORY_TOOLS, t => t.name), ['search_sessions', 'read_session', 'read_notes', 'remember', 'forget', 'remember_preference', 'drop_preference']);
  assert.ok(T.MEMORY_TOOLS.length <= 8 && T.MEMORY_TOOLS.every(t => /^[a-z_]{1,64}$/.test(t.name)), 'within what server.py accepts');
  assert.ok(T.prepMaterial('', done, [], []).startsWith('# Key facts\n1. Has a daughter'));
}
// the notes split into their three parts; a "### People" heading inside the updates stays in them
{
  const p = T.parseNotes('### SESSION NOTE\nThey talked about work.\n\n### CASE FILE UPDATES\n### People\nBoss: Kim.\n\n### KEY FACTS\n- Started a new job at the library in November 2026.\n2. Moved to Utrecht.\nNone');
  assert.equal(p.note, 'They talked about work.');
  assert.equal(p.updates, '### People\nBoss: Kim.');
  assert.deepEqual(Array.from(p.facts), ['Started a new job at the library in November 2026.', 'Moved to Utrecht.']);
  const q = T.parseNotes('### CASE FILE UPDATES\nNothing new.\n\n### KEY FACTS\nNone.');
  assert.equal(q.note, null); assert.equal(q.updates, 'Nothing new.'); assert.deepEqual(Array.from(q.facts), []);
  assert.equal(T.parseNotes('just text').note, null);
}

// how the person wants Clasp to talk: its own list, right after the instructions, overriding the default style
{
  const live = { n: 1, started: '2026-12-01T10:00:00Z', ended: null, messages: [{ role: 'user', content: 'Less questions please, just tell me what you think.', ts: '2026-12-01T10:01:00Z' }] };
  const st = { settings: { api, redact: '', crisisInfo: '113' }, caseFile: '', sessions: [live], entries: [], facts: [] };
  T.setState(st);
  let r = await T.runMemoryTool('remember_preference', { preference: 'Fewer questions; say plainly what you think.' }, { s: live, done: [], rules: [] });
  assert.equal(r.error, false); assert.match(r.note, /^noted how you want it to talk: Fewer questions/);
  T.addFact('Their brother is Pim.', 'you');
  assert.deepEqual(Array.from(T.styles(), f => f.text), ['Fewer questions; say plainly what you think.']);
  assert.deepEqual(Array.from(T.facts(), f => f.text), ['Their brother is Pim.'], 'the two lists stay apart');
  const sys = T.buildMessages(live, null)[0].content;
  const at = sys.indexOf('# How this person wants you to talk with them');
  assert.ok(at > sys.indexOf('Crisis contacts') && at < sys.indexOf('# Key facts'), 'right after the instructions');
  assert.ok(sys.includes('override the defaults under "How you talk" above, never the safety instructions') && sys.includes('1. Fewer questions'));
  r = await T.runMemoryTool('drop_preference', { preference: 1 }, { s: live, done: [], rules: [] });
  assert.equal(r.error, false); assert.equal(T.styles().length, 0);
  assert.ok(!T.buildMessages(live, null)[0].content.includes('# How this person wants'));
  const p = T.parseNotes('### SESSION NOTE\nn\n### CASE FILE UPDATES\nNothing new.\n### KEY FACTS\nNone.\n### HOW THEY WANT YOU TO TALK\n- Reply in Dutch.\n- Keep it short.');
  assert.deepEqual(Array.from(p.styles), ['Reply in Dutch.', 'Keep it short.']); assert.deepEqual(Array.from(p.facts), []);
  assert.equal(p.updates, 'Nothing new.');
}

console.log('page tests passed');
