// Queues the emails for this application in the outbox (CV 07 sends them).
// One recruiter summary for every application, plus the interview invitation
// when the candidate was auto-shortlisted.
const s = $('Settings').first().json;
const a = $('Score and decide').first().json;
const job = a._job;
const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const ev = JSON.parse(a.evidence_json);
const out = [];

if (a.status === 'invited') {
  const link = `${s.public_webhook_base}/cv/book?token=${a.booking_token}`;
  out.push({ json: {
    dedupe_key: `invite:${a.application_id}`,
    kind: 'interview_invite',
    application_id: a.application_id,
    to_email: a.email,
    subject: `Interview invitation: ${job.title} at ${s.company_name}`,
    body_html: `<p>Hi ${esc(a.candidate_name.split(' ')[0])},</p>` +
      `<p>Thank you for applying for <b>${esc(job.title)}</b>. We would like to meet you for a 45-minute interview.</p>` +
      `<p><a href="${link}">Choose a time that suits you</a></p>` +
      `<p>The link is personal. If none of the times work, just reply to this email.</p><p>${esc(s.company_name)} recruiting team</p>`,
    status: 'queued', attempts: 0, processed_at: '',
  } });
}

const rows = ev.criteria.map(c =>
  `<tr><td>${esc(c.name)}${c.must_have ? ' <b>(must)</b>' : ''}</td><td>${c.score}/4${c.verified ? '' : ' ⚠️'}</td><td><i>${esc(c.evidence)}</i></td></tr>`
).join('');
const label = { shortlist: 'Shortlist', review: 'Review', not_a_fit: 'Not a fit (needs your confirmation)', manual_review: 'Manual review needed' }[a.recommendation];
out.push({ json: {
  dedupe_key: `recruiter:${a.application_id}`,
  kind: 'recruiter_summary',
  application_id: a.application_id,
  to_email: job.interviewer_email,
  subject: `[${label}] ${a.candidate_name} for ${job.title}${a.score === null ? '' : ` (${a.score}/100)`}`,
  body_html: `<p><b>${esc(a.candidate_name)}</b> applied for <b>${esc(job.title)}</b> (${esc(a.application_id)}).</p>` +
    `<p>Score: <b>${a.score === null ? 'n/a' : a.score + '/100'}</b> · Must-haves met: <b>${a.must_haves_met ? 'yes' : 'no'}</b> · Recommendation: <b>${esc(label)}</b>` +
    `${a.status === 'invited' ? ' · <b>Interview invitation sent automatically</b>' : ''}</p>` +
    `${a.flags ? `<p>Flags: ${esc(a.flags)}</p>` : ''}<p>${esc(a.summary)}</p>` +
    `<table border="1" cellpadding="4" cellspacing="0"><tr><th>Criterion</th><th>Score</th><th>Evidence from the CV</th></tr>${rows}</table>` +
    `<p>Strengths: ${esc(a.strengths)}<br>Gaps: ${esc(a.gaps)}</p>` +
    `<p>Questions to ask:</p><ul>${a._interview_questions.map(q => `<li>${esc(q)}</li>`).join('')}</ul>` +
    `<p>Decide in the recruiter form: ${s.public_form_base}/cv-recruiter-decision?application_id=${encodeURIComponent(a.application_id)}</p>`,
  status: 'queued', attempts: 0, processed_at: '',
} });
return out;
