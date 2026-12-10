// Turns the model's rubric into a safe, deterministic scoring rubric.
// The model only proposes criteria; this node decides what is kept.
const job = $('Normalize job').item.json;

function readModelJson(j) {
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
  try {
    return JSON.parse(raw.replace(/^\s*```(?:json)?/i, '').replace(/```\s*$/, '').trim());
  } catch (e) {
    return null;
  }
}

const model = readModelJson($json);
if (!model || !Array.isArray(model.criteria)) {
  throw new Error('The AI did not return a valid rubric. Nothing was saved; submit the job again.');
}

// Criteria that must never be scored: protected characteristics or proxies for them.
const BANNED = /\b(age|young|old|gender|male|female|sex|race|ethnic|nationality|native speaker|religio|marital|married|pregnan|children|disabilit|health|photo|appearance|culture fit|citizenship)\b/i;

const seen = new Set();
const criteria = [];
const dropped = [];
for (const c of model.criteria) {
  const name = String(c?.name || '').trim().slice(0, 80);
  const description = String(c?.description || '').trim().slice(0, 300);
  if (!name) continue;
  if (BANNED.test(name) || BANNED.test(description)) { dropped.push(name); continue; }
  let id = String(c?.id || name).toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_|_$/g, '').slice(0, 40) || 'c' + criteria.length;
  while (seen.has(id)) id += '_2';
  seen.add(id);
  const weight = Math.min(5, Math.max(1, Math.round(Number(c?.weight) || 1)));
  criteria.push({ id, name, description, weight, must_have: c?.must_have === true });
  if (criteria.length === 8) break;
}

if (criteria.length < 3) {
  throw new Error(`Rubric too small after safety filtering (${criteria.length} criteria). Add more detail to the job description.`);
}
// At most 3 must-haves: a long knock-out list rejects good people for wording differences.
let mustHaves = 0;
for (const c of criteria) {
  if (c.must_have) { mustHaves += 1; if (mustHaves > 3) c.must_have = false; }
}

const minYears = Number.isFinite(Number(model.min_years_experience)) && model.min_years_experience !== null
  ? Math.max(0, Math.min(20, Number(model.min_years_experience))) : null;

const rubric = { version: 1, criteria, min_years_experience: minYears, dropped_criteria: dropped };

return [{
  json: {
    job_code: job.job_code,
    title: job.title,
    location: job.location,
    description: job.description,
    rubric_json: JSON.stringify(rubric),
    shortlist_threshold: job.shortlist_threshold,
    review_threshold: job.review_threshold,
    interviewer_email: job.interviewer_email,
    status: 'open',
    rubric,
  },
}];
