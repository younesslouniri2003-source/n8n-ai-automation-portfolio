// Combines input validation, the job lookup and the duplicate check into one decision.
const a = $('Validate application').first().json;
const jobRow = $('Load job').first().json;
const prev = $('Find previous application').first().json;
const job = jobRow && jobRow.job_code ? jobRow : null;
const duplicate = !!(prev && prev.application_id);

let ok = a.ok;
let status = 200;
let message = '';
if (!a.ok) {
  status = 400;
  message = a.errors.join(' ');
} else if (!job) {
  ok = false; status = 404;
  message = 'This job opening does not exist. Please use the link from the job post.';
} else if (job.status !== 'open') {
  ok = false; status = 409;
  message = 'This job opening is closed and no longer accepts applications.';
} else if (duplicate) {
  // Same email + same job: keep the first application, do not score twice.
  ok = false; status = 409;
  message = 'You have already applied to this role. We will get back to you soon.';
}

let rubric = null;
if (ok) {
  try { rubric = JSON.parse(job.rubric_json); } catch (e) { rubric = null; }
  if (!rubric || !Array.isArray(rubric.criteria) || rubric.criteria.length === 0) {
    throw new Error(`Job ${job.job_code} has no valid rubric_json`);
  }
}

return [{ json: { ...a, ok, http_status: status, user_message: message, duplicate, job, rubric } }];
