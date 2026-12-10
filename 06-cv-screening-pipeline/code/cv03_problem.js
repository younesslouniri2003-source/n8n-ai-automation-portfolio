// One place that turns every "cannot book" case into a friendly page.
const s = $('Settings').first().json;
const check = $('Check booking request').first().json;
let reason = check.reason;
if (check.ok) {
  let claimed = '';
  try { claimed = $('Claim slot (only if still free)').first().json.slot_id || ''; } catch (e) { claimed = ''; }
  reason = claimed ? 'already_booked' : 'slot_taken';
}
const backLink = `${s.public_webhook_base}/cv/book?token=${encodeURIComponent(check.token)}`;
const PAGES = {
  invalid_token: [404, 'Link not valid', '<p>This booking link is not valid. Please use the link in your invitation email.</p>'],
  already_booked: [409, 'You already have an interview', `<p>You already booked an interview. <a href="${backLink}">See your booking</a>.</p>`],
  not_invited: [410, 'Link not active', '<p>This invitation is no longer active. Please reply to your invitation email.</p>'],
  slot_not_for_this_job: [400, 'Time not available', `<p>That time is not available. <a href="${backLink}">Pick another time</a>.</p>`],
  slot_taken: [409, 'That time was just taken', `<p>Someone booked that time a moment ago. <a href="${backLink}">Pick another time</a>.</p>`],
};
const [status, title, body] = PAGES[reason] || [400, 'Something went wrong', '<p>Please try again from your invitation email.</p>'];
const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${title}</title><style>body{font-family:system-ui,sans-serif;max-width:560px;margin:40px auto;padding:0 16px;color:#1f2937}</style></head><body><h1>${title}</h1>${body}</body></html>`;
return [{ json: { http_status: status, html, reason } }];
