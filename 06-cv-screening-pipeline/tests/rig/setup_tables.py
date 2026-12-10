import json, urllib.request
import os
RIG = os.environ.get('N8N_RIG', os.path.expanduser('~/n8n-local'))
K=open(os.path.join(RIG, 'apikey')).read().strip()
def api(method, path, body=None):
    req=urllib.request.Request('http://localhost:5678/api/v1'+path, method=method, data=json.dumps(body).encode() if body is not None else None, headers={'X-N8N-API-KEY':K,'content-type':'application/json'})
    try:
        return json.loads(urllib.request.urlopen(req).read() or b'{}')
    except urllib.error.HTTPError as e:
        return {'error': e.code, 'body': e.read().decode()[:500]}
S='string'; N='number'; B='boolean'
tables = {
 'cv_jobs': [('job_code',S),('title',S),('location',S),('description',S),('rubric_json',S),('shortlist_threshold',N),('review_threshold',N),('interviewer_email',S),('status',S)],
 'cv_applications': [('application_id',S),('job_code',S),('candidate_name',S),('email',S),('source',S),('resume_chars',N),('score',N),('must_haves_met',B),('recommendation',S),('status',S),('summary',S),('strengths',S),('gaps',S),('evidence_json',S),('flags',S),('booking_token',S),('interview_slot_id',S),('interview_start',S),('decided_by',S),('retention_until',S)],
 'cv_slots': [('slot_id',S),('job_code',S),('start_at',S),('end_at',S),('interviewer_email',S),('status',S),('application_id',S)],
 'cv_outbox': [('dedupe_key',S),('kind',S),('application_id',S),('to_email',S),('subject',S),('body_html',S),('status',S),('attempts',N),('processed_at',S)],
 'cv_errors': [('workflow_name',S),('node_name',S),('message',S),('execution_id',S),('execution_url',S)],
}
if __name__=='__main__':
    for n,cols in tables.items():
        r=api('POST','/data-tables',{'name':n,'columns':[{'name':a,'type':b} for a,b in cols]})
        print(n, r.get('id'), r.get('error'), r.get('body','')[:200])
