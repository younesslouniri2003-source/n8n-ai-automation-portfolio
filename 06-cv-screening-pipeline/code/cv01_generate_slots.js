// Creates bookable interview slots for the new job: the next N working days,
// at fixed local times. In production, replace this with the interviewer's
// real free/busy (Google Calendar "availability") before offering slots.
const s = $('Settings').first().json;
const job = $('Validate rubric').first().json;
const tz = s.timezone;
const times = String(s.slot_times).split(',').map(t => t.trim()).filter(Boolean);
const out = [];
let day = DateTime.now().setZone(tz).startOf('day').plus({ days: 1 });
let added = 0;
while (added < s.slot_days) {
  if (day.weekday <= 5) {
    for (const t of times) {
      const [h, m] = t.split(':').map(Number);
      const start = day.set({ hour: h, minute: m || 0 });
      const end = start.plus({ minutes: s.slot_minutes });
      out.push({ json: {
        slot_id: `${job.job_code}-${start.toFormat('yyyyLLdd-HHmm')}`,
        job_code: job.job_code,
        start_at: start.toISO({ suppressMilliseconds: true }),
        end_at: end.toISO({ suppressMilliseconds: true }),
        interviewer_email: job.interviewer_email,
        status: 'free',
        application_id: '',
      } });
    }
    added += 1;
  }
  day = day.plus({ days: 1 });
}
return out;
