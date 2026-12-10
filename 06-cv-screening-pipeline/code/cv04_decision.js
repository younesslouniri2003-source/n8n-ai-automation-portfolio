// Recruiter decision rules: which status changes are allowed and which email goes out.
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
const form = $('Recruiter decision form').first().json;
const app = $('Load application').first().json;
const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const decisionRaw = String(form.decision ?? form['Decision'] ?? '');
const decision = /invite/i.test(decisionRaw) ? 'invite' : /reject/i.test(decisionRaw) ? 'reject' : /hold/i.test(decisionRaw) ? 'hold' : '';
const recruiter = form.user?.email ?? form.formUser?.email ?? form.n8nUser?.email ?? 'recruiter';
const note = String(form.note ?? form['Note'] ?? '').slice(0, 500);

const fail = msg => [{ json: { allowed: false, result_title: 'Decision not saved', result_text: msg } }];
if (!app || !app.application_id) return fail('No application with this ID.');
if (!decision) return fail('Choose a decision.');

const from = app.status;
const ALLOWED = {
  invite: ['awaiting_recruiter', 'on_hold', 'rejected'],
  reject: ['awaiting_recruiter', 'on_hold', 'invited'],
  hold: ['awaiting_recruiter', 'invited'],
};
if (!ALLOWED[decision].includes(from)) {
  return fail(`Cannot ${decision} an application that is "${from}".` + (from === 'booked' ? ' The interview is already booked: cancel it in the calendar first.' : ''));
}

const first = esc(app.candidate_name.split(' ')[0]);
let status = from;
let token = app.booking_token || '';
let message = null;

if (decision === 'invite') {
  status = 'invited';
  token = secureToken();
  message = {
    dedupe_key: `invite:${app.application_id}:${token.slice(0, 8)}`,
    kind: 'interview_invite',
    subject: `Interview invitation from ${s.company_name}`,
    body_html: `<p>Hi ${first},</p><p>Thank you for your application. We would like to meet you for a 45-minute interview.</p>` +
      `<p><a href="${s.public_webhook_base}/cv/book?token=${token}">Choose a time that suits you</a></p><p>${esc(s.company_name)} recruiting team</p>`,
  };
} else if (decision === 'reject') {
  status = 'rejected';
  token = '';
  message = {
    dedupe_key: `rejection:${app.application_id}`,
    kind: 'rejection',
    subject: `Your application at ${s.company_name}`,
    body_html: `<p>Hi ${first},</p><p>Thank you for your interest and for the time you spent on your application. ` +
      `After careful review we have decided not to move forward with your application for this role.</p>` +
      `<p>We will keep your details for ${Math.round(s.retention_days / 30)} months in case a suitable role opens, then delete them. Reply to this email if you want them deleted earlier.</p>` +
      `<p>We wish you every success.<br>${esc(s.company_name)} recruiting team</p>`,
  };
} else {
  status = 'on_hold';
}

return [{ json: {
  allowed: true,
  application_id: app.application_id,
  new_status: status,
  booking_token: token,
  decided_by: `${recruiter}${note ? ': ' + note : ''}`.slice(0, 300),
  message: message ? { ...message, application_id: app.application_id, to_email: app.email, status: 'queued', attempts: 0, processed_at: '' } : null,
  result_title: 'Decision saved',
  result_text: `${app.candidate_name} (${app.application_id}): ${from} → ${status}.` + (message ? ' The email is queued in the outbox.' : ''),
} }];
