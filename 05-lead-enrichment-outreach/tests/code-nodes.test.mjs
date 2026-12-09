// Offline tests for the Code-node logic of LE 01.
// The code is read straight from the exported workflow JSON, so the tests always
// exercise exactly what is imported into n8n. Run: node --test tests/
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const wf = JSON.parse(readFileSync(new URL('../workflows/01-lead-intake-enrichment-scoring.json', import.meta.url)));
const node = name => wf.nodes.find(n => n.name === name);
const CFG = JSON.parse(node('Settings & ICP').parameters.assignments.assignments[0].value);

// Minimal stand-in for the n8n Code-node globals the scripts use.
function run(name, { json = {}, all = [], refs = {} } = {}) {
  const fn = new Function('$input', '$json', '$', '$now', node(name).parameters.jsCode);
  const $ = ref => ({ item: { json: refs[ref] } });
  const $now = { toISO: () => '2026-12-09T10:00:00.000Z' };
  return fn({ all: () => all.map(j => ({ json: j })), item: { json } }, json, $, $now);
}
const modelOut = obj => ({ output: [{ type: 'message', content: [{ type: 'output_text', text: JSON.stringify(obj) }] }] });

test('normalize: cleans, validates and de-duplicates a batch', () => {
  const out = run('Normalize & validate', { all: [
    { first_name: ' Mara ', email: 'Mara@Acme.io ', website: 'www.acme.io/about', cfg: CFG },
    { first_name: 'Mara', email: 'mara@acme.io', cfg: CFG },
    { first_name: 'X', email: 'not-an-email', cfg: CFG },
    { body: { firstName: 'Web', email: 'web@shop.co', job_title: 'COO' }, cfg: CFG },
    { first_name: 'Free', email: 'free@gmail.com', cfg: CFG },
  ] }).map(i => i.json);
  assert.equal(out[0].email, 'mara@acme.io');
  assert.equal(out[0].website, 'https://www.acme.io');
  assert.equal(out[0].domain, 'acme.io');
  assert.equal(out[0].valid, true);
  assert.equal(out[1].invalid_reason, 'duplicate in this batch');
  assert.match(out[2].invalid_reason, /invalid email/);
  assert.equal(out[3].source, 'webhook');
  assert.equal(out[3].role, 'COO');
  assert.equal(out[3].website, 'https://shop.co', 'company email domain is used as website');
  assert.equal(out[4].free_mail, true);
  assert.equal(out[4].website, '', 'free-mail domains are never scraped');
});

const leadCtx = (over = {}) => ({
  email: 'mara@acme.io', first_name: 'Mara', company: 'Acme', role: 'COO', website: 'https://acme.io', domain: 'acme.io',
  source: 'demo', lead_message: 'help', free_mail: false, research_source: 'website',
  website_text: 'Acme ships 4,000 parcels a day from three warehouses across Europe. We are hiring.', cfg: CFG, ...over,
});
const research = (over = {}) => ({
  company_summary: 'Acme is a logistics company.', industry: 'logistics', company_size_estimate: '51-200',
  automation_opportunities: [{ area: 'shipment tracking', why: 'many parcels' }],
  personalization_hooks: [{ fact: 'Ships 4,000 parcels a day', evidence_quote: 'Acme ships 4,000 parcels a day from three warehouses' }],
  fit: { industry_fit: 9, size_fit: 9, role_fit: 9, need_fit: 9 }, intent_score: 8,
  disqualified: false, disqualify_reason: null, reasoning: 'Good fit.', ...over,
});

test('validate & score: hot lead with a verified hook gets a draft', () => {
  const r = run('Validate & score', { json: modelOut(research()), refs: { 'Build research context': leadCtx() } }).json;
  assert.equal(r.record.score, 87); // round(90*0.7 + 80*0.3)
  assert.equal(r.record.tier, 'hot');
  assert.equal(r.draft, true);
  assert.equal(r.record.status, 'drafting');
  assert.equal(r.hooks.length, 1);
});

test('validate & score: invented quotes are dropped and block the draft', () => {
  const r = run('Validate & score', { json: modelOut(research({ personalization_hooks: [{ fact: 'Raised $20M', evidence_quote: 'we just raised a 20 million series B' }] })), refs: { 'Build research context': leadCtx() } }).json;
  assert.equal(r.hooks.length, 0);
  assert.equal(r.draft, false);
  assert.equal(r.record.status, 'needs_review');
  assert.match(r.record.score_reasons, /dropped an unverified hook/);
});

test('validate & score: model failure and disqualification are handled', () => {
  const failed = run('Validate & score', { json: { error: 'timeout' }, refs: { 'Build research context': leadCtx() } }).json;
  assert.equal(failed.record.status, 'needs_review');
  assert.equal(failed.record.confidence, 'none');
  const dq = run('Validate & score', { json: modelOut(research({ disqualified: true, disqualify_reason: 'competitor' })), refs: { 'Build research context': leadCtx() } }).json;
  assert.equal(dq.record.tier, 'disqualified');
  assert.ok(dq.record.score <= 20);
  const free = run('Validate & score', { json: modelOut(research()), refs: { 'Build research context': leadCtx({ free_mail: true, research_source: 'none', website: '' }) } }).json;
  assert.equal(free.record.score, 67, 'personal email -10, no website -10');
});

const draftRefs = () => {
  const prev = run('Validate & score', { json: modelOut(research()), refs: { 'Build research context': leadCtx() } }).json;
  return { 'Validate & score': prev, 'Build research context': leadCtx() };
};
const goodBody = `Hi Mara,\n\nShipping 4,000 parcels a day means a lot of tracking emails. We build n8n workflows that send them automatically.\n\nWould a 15-minute call next week make sense?\n\nYouness\n\n${CFG.opt_out_line}`;

test('draft guardrails: a clean draft becomes draft_ready', () => {
  const r = run('Check draft guardrails', { json: modelOut({ subject: 'parcel tracking at acme', body: goodBody, hook_used: 'Ships 4,000 parcels a day' }), refs: draftRefs() }).json;
  assert.equal(r.draft_issues, '');
  assert.equal(r.status, 'draft_ready');
});

test('draft guardrails: placeholders, claims, missing opt-out and fake hooks are caught', () => {
  const bad = 'Hi [First Name], we guarantee a 40% cost cut. Youness';
  const r = run('Check draft guardrails', { json: modelOut({ subject: 'quick question', body: bad, hook_used: 'They raised money' }), refs: draftRefs() }).json;
  assert.equal(r.status, 'needs_review');
  for (const issue of ['placeholder', 'opt-out line missing', 'unsupported claim', 'banned subject phrase', 'not one of the verified hooks', 'does not greet']) {
    assert.match(r.draft_issues, new RegExp(issue));
  }
});
