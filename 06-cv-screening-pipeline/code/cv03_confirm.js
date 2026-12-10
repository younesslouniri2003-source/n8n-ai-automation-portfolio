// The slot is ours and the application is marked booked: queue confirmations
// for the candidate and the interviewer, and build the confirmation page.
const s = $('Settings').first().json;
const slot = $('Claim slot (only if still free)').first().json;
const app = $('Find application by token').first().json;
const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const start = DateTime.fromISO(slot.start_at).setZone(s.timezone);
const when = start.toFormat("cccc d LLLL yyyy 'at' HH:mm");
const messages = [
  {
    dedupe_key: `booked:${app.application_id}`,
    kind: 'booking_confirmation',
    application_id: app.application_id,
    to_email: app.email,
    subject: `Interview confirmed: ${when}`,
    body_html: `<p>Hi ${esc(app.candidate_name.split(' ')[0])},</p><p>Your interview is confirmed for <b>${esc(when)}</b> (${esc(s.timezone)}). A calendar invitation with the video link follows.</p><p>${esc(s.company_name)} recruiting team</p>`,
  },
  {
    dedupe_key: `booked-interviewer:${app.application_id}`,
    kind: 'interviewer_notice',
    application_id: app.application_id,
    to_email: slot.interviewer_email,
    subject: `Interview booked: ${app.candidate_name}, ${when}`,
    body_html: `<p><b>${esc(app.candidate_name)}</b> (${esc(app.application_id)}, score ${app.score ?? 'n/a'}/100) booked <b>${esc(when)}</b>.</p><p>${esc(app.summary)}</p>`,
  },
].map(m => ({ json: { ...m, status: 'queued', attempts: 0, processed_at: '' } }));

const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Interview confirmed</title><style>body{font-family:system-ui,sans-serif;max-width:560px;margin:40px auto;padding:0 16px;color:#1f2937}</style></head>` +
  `<body><h1>You're booked ✅</h1><p>See you on <b>${esc(when)}</b> (${esc(s.timezone)}). We have emailed you the details.</p></body></html>`;
return messages.map((m, i) => ({ json: { ...m.json, _html: i === 0 ? html : undefined, _start: slot.start_at, _end: slot.end_at } }));
