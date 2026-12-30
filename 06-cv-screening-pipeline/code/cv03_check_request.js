// POST /cv/book : checks the booking request before touching the slot.
const app = $('Find application by token').first().json;
const req = $('Normalize booking request').first().json;
let ok = false;
let status = 200;
let reason = '';
if (!app || !app.application_id) { status = 404; reason = 'invalid_token'; }
else if (app.status === 'booked') { status = 409; reason = 'already_booked'; }
else if (app.status !== 'invited') { status = 410; reason = 'not_invited'; }
else if (!req.slot_id.startsWith(app.job_code + '-')) { status = 400; reason = 'slot_not_for_this_job'; }
else ok = true;
return [{ json: { ok, http_status: status, reason, slot_id: req.slot_id, token: req.token, application_id: app?.application_id || '', job_code: app?.job_code || '' } }];
