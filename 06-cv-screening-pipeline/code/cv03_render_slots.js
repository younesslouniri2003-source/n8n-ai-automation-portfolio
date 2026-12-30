// GET /cv/book?token=... : shows the candidate the free interview times.
const s = $('Settings').first().json;
const app = $('Find application by token').first().json;
const slotsRaw = $('Load free slots').all().map(i => i.json).filter(r => r && r.slot_id);
const esc = v => String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const page = (title, body) => `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(title)}</title>` +
  `<style>body{font-family:system-ui,sans-serif;max-width:560px;margin:40px auto;padding:0 16px;color:#1f2937}h1{font-size:1.4rem}button{display:block;width:100%;margin:8px 0;padding:12px;border:1px solid #2563eb;background:#fff;color:#1d4ed8;border-radius:8px;font-size:1rem;cursor:pointer}button:hover{background:#eff6ff}.muted{color:#6b7280;font-size:.9rem}</style></head>` +
  `<body><h1>${esc(title)}</h1>${body}<p class="muted">${esc(s.company_name)} recruiting</p></body></html>`;

let status = 200;
let html;
if (!app || !app.application_id) {
  status = 404;
  html = page('Link not valid', '<p>This booking link is not valid or has expired. Please reply to your invitation email.</p>');
} else if (app.status === 'booked') {
  const when = DateTime.fromISO(app.interview_start).setZone(s.timezone).toFormat("cccc d LLLL yyyy 'at' HH:mm");
  html = page('You are already booked', `<p>Your interview is on <b>${esc(when)}</b> (${esc(s.timezone)}). Check your email for the details.</p>`);
} else if (app.status !== 'invited') {
  status = 410;
  html = page('Link not active', '<p>This invitation is no longer active. Please reply to your invitation email if you think this is a mistake.</p>');
} else {
  const earliest = DateTime.now().plus({ hours: s.min_notice_hours });
  const slots = slotsRaw
    .filter(r => r.status === 'free' && DateTime.fromISO(r.start_at) > earliest)
    .sort((x, y) => x.start_at.localeCompare(y.start_at))
    .slice(0, s.max_slots_shown);
  if (slots.length === 0) {
    html = page('No times available right now', '<p>All interview times are taken. Our recruiter has been told and will email you new times.</p>');
  } else {
    const buttons = slots.map(r => {
      const label = DateTime.fromISO(r.start_at).setZone(s.timezone).toFormat("ccc d LLL · HH:mm");
      return `<button name="slot_id" value="${esc(r.slot_id)}">${esc(label)}</button>`;
    }).join('');
    html = page(`Pick your interview time, ${app.candidate_name.split(' ')[0]}`,
      `<p>45 minutes, video call. Times are shown in ${esc(s.timezone)}.</p>` +
      `<form method="post" action="${s.public_webhook_base}/cv/book"><input type="hidden" name="token" value="${esc(app.booking_token)}">${buttons}</form>`);
  }
}
return [{ json: { http_status: status, html } }];
