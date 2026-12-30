// Deterministic scoring. The model gives per-criterion scores and quotes;
// THIS node computes the final score and the recommendation, so the decision
// logic is auditable and the same for every candidate.
function secureToken(bytes = 24) {
  // Booking links are bearer tokens, so they must come from a cryptographic RNG.
  try { return require('crypto').randomBytes(bytes).toString('hex'); } catch (e) { /* module not allowed */ }
  if (globalThis.crypto && globalThis.crypto.getRandomValues) {
    const a = new Uint8Array(bytes); globalThis.crypto.getRandomValues(a);
    return Array.from(a, b => b.toString(16).padStart(2, '0')).join('');
  }
  throw new Error('No secure random generator in the Code node. Allow the crypto module (NODE_FUNCTION_ALLOW_BUILTIN=crypto).');
}
const s = $('Settings').first().json;
const a = $('Build screening prompt').first().json;
const rubric = a.rubric;
const job = a.job;
const flags = [...a.flags];

function readModelJson(j) {
  if (j.error) return null;
  let raw = null;
  if (Array.isArray(j.output)) {
    const msg = j.output.find(o => o.type === 'message') || j.output[0];
    const part = (msg?.content || []).find(c => c.type === 'output_text') || msg?.content?.[0];
    raw = part?.text ?? null;
  } else {
    raw = j.text ?? j.output ?? j.content ?? null;
  }
  if (raw && typeof raw === 'object') return raw;
  if (typeof raw !== 'string') return null;
  try { return JSON.parse(raw.replace(/^\s*```(?:json)?/i, '').replace(/```\s*$/, '').trim()); } catch (e) { return null; }
}
const norm = t => String(t || '').toLowerCase().replace(/[‘’]/g, "'").replace(/[“”]/g, '"').replace(/[^a-z0-9%+#.' ]+/g, ' ').replace(/\s+/g, ' ').trim();

const m = readModelJson($json);
const aiFailed = !m || !Array.isArray(m.criteria);
if (aiFailed) flags.push('ai_unavailable');

// Rule-based prompt-injection check, independent of the model's own flag.
const INJECTION = /(ignore (all |any )?(previous|prior|above) (instructions|rules)|disregard (the )?(rubric|instructions)|you are (now )?(an? )?(ai|assistant|language model)|system prompt|give (me|this candidate) (a )?(score|rating) of|score (me|this cv) (as )?(100|10\/10|4\/4)|rate this (cv|candidate) (as )?(perfect|excellent))/i;
if (INJECTION.test(a.resume_text) || m?.suspected_prompt_injection === true) flags.push('prompt_injection_suspected');

const cvNorm = norm(a.resume_text);
const evidence = [];
let weighted = 0;
let totalWeight = 0;
let mustHavesMet = true;
let unverified = 0;
for (const c of rubric.criteria) {
  const got = aiFailed ? null : m.criteria.find(x => x && x.id === c.id);
  let score = Math.max(0, Math.min(4, Math.round(Number(got?.score) || 0)));
  const quote = String(got?.evidence || '').trim();
  // Anti-hallucination: the quote must really be in the CV (whitespace/punctuation tolerant).
  // The model saw a redacted CV, so redaction markers are removed before matching.
  const q = norm(quote.replace(/\[(email|link|phone|candidate|personal detail removed)\]/gi, ' '));
  const verified = score === 0 || (q.length >= 8 && cvNorm.includes(q.slice(0, 120)));
  if (!verified) { unverified += 1; score = Math.min(score, 1); }
  weighted += c.weight * (score / 4);
  totalWeight += c.weight;
  if (c.must_have && score < 2) mustHavesMet = false;
  evidence.push({ id: c.id, name: c.name, must_have: c.must_have, weight: c.weight, score, evidence: quote.slice(0, 300), verified, reasoning: String(got?.reasoning || '').slice(0, 300) });
}
if (unverified > 0) flags.push(`unverified_evidence:${unverified}`);

const score = aiFailed ? null : Math.round((weighted / totalWeight) * 100);
const years = Number.isFinite(Number(m?.years_relevant_experience)) && m?.years_relevant_experience !== null ? Number(m.years_relevant_experience) : null;

let recommendation;
if (aiFailed || flags.includes('resume_text_unreadable') || flags.includes('prompt_injection_suspected')) recommendation = 'manual_review';
else if (score >= job.shortlist_threshold && mustHavesMet) recommendation = 'shortlist';
else if (score >= job.review_threshold) recommendation = 'review';
else recommendation = 'not_a_fit';

// Only a clear shortlist is invited automatically (if enabled). Nobody is ever rejected
// automatically: "not_a_fit" waits for a recruiter to confirm in CV 06.
const autoInvite = recommendation === 'shortlist' && s.auto_invite_shortlisted === true;
const token = autoInvite ? secureToken() : '';
const status = autoInvite ? 'invited' : 'awaiting_recruiter';

const list = v => (Array.isArray(v) ? v : []).map(x => String(x).slice(0, 200)).slice(0, 3);
return [{
  json: {
    application_id: a.application_id,
    job_code: a.job_code,
    candidate_name: a.candidate_name,
    email: a.email,
    source: a.source,
    resume_chars: a.resume_chars,
    score,
    must_haves_met: aiFailed ? false : mustHavesMet,
    recommendation,
    status,
    summary: aiFailed ? 'AI screening unavailable: please read this CV manually.' : String(m.summary || '').slice(0, 600),
    strengths: list(m?.strengths).join(' | '),
    gaps: list(m?.gaps).join(' | '),
    evidence_json: JSON.stringify({ criteria: evidence, years_relevant_experience: years, interview_questions: list(m?.interview_questions), model: s.model }),
    flags: flags.join(','),
    booking_token: token,
    interview_slot_id: '',
    interview_start: '',
    decided_by: autoInvite ? 'auto:shortlist' : '',
    retention_until: DateTime.now().plus({ days: s.retention_days }).toISODate(),
    // not stored, used by the next nodes
    _job: job,
    _interview_questions: list(m?.interview_questions),
  },
}];
