// Both entry points (form + API) arrive here with the same fields.
// Validates input and builds the application record skeleton. Never throws:
// invalid input becomes { ok: false } and is answered politely.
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
const j = $json;
const errors = [];
const name = String(j.candidate_name || '').replace(/\s+/g, ' ').trim().slice(0, 120);
const email = String(j.email || '').trim().toLowerCase();
const jobCode = String(j.job_code || '').trim().toUpperCase();
let text = String(j.resume_text || '').replace(/\u0000/g, '').replace(/[ \t]+/g, ' ').replace(/\n{3,}/g, '\n\n').trim();

if (name.length < 2) errors.push('Please enter your full name.');
if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) errors.push('Please enter a valid email address.');
if (!/^JOB-[A-Z0-9-]{4,30}$/.test(jobCode)) errors.push('This application link is missing a valid job code.');
if (j.consent !== true && j.consent !== 'true') errors.push('Please accept the privacy notice so we can process your CV.');
if (j.file_problem) errors.push(j.file_problem);

const flags = [];
// A scanned (image-only) PDF gives little or no text. We keep the application
// and send it to a human instead of scoring an empty CV as "weak".
if (!j.file_problem && text.length < s.min_resume_chars) flags.push('resume_text_unreadable');
const truncated = text.length > s.max_resume_chars;
if (truncated) { text = text.slice(0, s.max_resume_chars); flags.push('resume_truncated'); }

const applicationId = 'APP-' + DateTime.now().setZone(s.timezone).toFormat('yyLLdd') + '-' + secureToken(4).toUpperCase();

return {
  json: {
    ok: errors.length === 0,
    errors,
    source: j.source,
    application_id: applicationId,
    candidate_name: name,
    email,
    job_code: jobCode,
    resume_text: text,
    resume_chars: text.length,
    flags,
  },
};
