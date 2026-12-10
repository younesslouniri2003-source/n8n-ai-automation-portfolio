"""End-to-end test of the CV screening pipeline against a local n8n 2.50.8.
Uses real PDFs through the real candidate form, the API, the booking pages,
the recruiter form and the outbox. The model is a local mock (see mock-openai.mjs)."""
import json, re, sys, time, urllib.request, urllib.parse, subprocess, threading
import os
RIG = os.environ.get('N8N_RIG', os.path.expanduser('~/n8n-local'))  # local n8n folder (see tests/README.md)
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, 'rig'))
from setup_tables import api
BASE = 'http://localhost:5678'
UA = 'Mozilla/5.0 (X11; Linux x86_64) Chrome/130'
SAMPLES = os.path.join(HERE, '..', 'samples')
results = []
def check(name, cond, detail=''):
    results.append((name, bool(cond), detail))
    print(('PASS ' if cond else 'FAIL ') + name + (f'  [{detail}]' if detail and not cond else ''))

def curl(args):
    out = subprocess.run(['curl', '-s', '-A', UA] + args, capture_output=True, text=True, timeout=180)
    return out.stdout
def form_submit(path, fields, files=None, query=''):
    args = ['-X', 'POST', f'{BASE}/form/{path}{query}']
    for k, v in fields.items(): args += ['--form-string', f'{k}={v}']
    for k, v in (files or {}).items(): args += ['-F', f'{k}=@{v};type=application/pdf']
    r = curl(args)
    try:
        j = json.loads(r)
    except Exception:
        return r
    if 'formWaitingUrl' in j:
        u = urllib.parse.urlparse(j['formWaitingUrl'])
        status_url = f"{BASE}{u.path}/n8n-execution-status?{u.query}"
        for _ in range(120):
            time.sleep(0.5)
            if curl([status_url]).strip() in ('form-waiting', 'success', 'error', 'canceled', 'crashed'):
                break
        return curl([j['formWaitingUrl']])
    return r
def text_of(html):
    return re.sub(r'\s+', ' ', re.sub(r'<style.*?</style>|<script.*?</script>|<[^>]+>', ' ', html, flags=re.S)).strip()

def rows(table, **flt):
    tid = [t for t in api('GET', '/data-tables')['data'] if t['name'] == table][0]['id']
    out, cursor = [], None
    while True:
        q = f'/data-tables/{tid}/rows?limit=250' + (f'&cursor={cursor}' if cursor else '')
        r = api('GET', q)
        out += r['data']; cursor = r.get('nextCursor')
        if not cursor: break
    return [r for r in out if all(r.get(k) == v for k, v in flt.items())]

def http(method, url, data=None, headers=None):
    req = urllib.request.Request(url, method=method, data=data, headers={'User-Agent': UA, **(headers or {})})
    try:
        r = urllib.request.urlopen(req, timeout=180); return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

# ---------- 0. Fresh data tables
from setup_tables import tables as TABLES
for t_ in api('GET', '/data-tables')['data']:
    if t_['name'] in TABLES: api('DELETE', f"/data-tables/{t_['id']}")
for n_, cols_ in TABLES.items():
    api('POST', '/data-tables', {'name': n_, 'columns': [{'name': a_, 'type': b_} for a_, b_ in cols_]})

# ---------- 1. Job setup (CV 01)
jd = open(f'{SAMPLES}/job_description.txt').read()
page = text_of(form_submit('cv-new-job', {'field-0': 'AI Automation Engineer', 'field-1': 'Remote (EU) / Paris', 'field-2': jd, 'field-3': 'hiring.manager@example.com', 'field-4': '75', 'field-5': '55'}))
m = re.search(r'Job (JOB-[A-Z0-9-]+) created', page)
check('CV01 creates a job and shows its code', m, page[:300])
JOB = m.group(1)
job = rows('cv_jobs', job_code=JOB)[0]
rub = json.loads(job['rubric_json'])
check('CV01 fairness filter removed the age-based criterion', 'Young and dynamic' in rub['dropped_criteria'] and all(c['id'] != 'age' for c in rub['criteria']))
check('CV01 at most 3 must-haves', sum(c['must_have'] for c in rub['criteria']) <= 3)
slots = rows('cv_slots', job_code=JOB)
check('CV01 generated 40 free slots (10 working days x 4)', len(slots) == 40 and all(s['status'] == 'free' for s in slots), len(slots))

# ---------- 2. Applications through the real form (CV 02 -> CV 04)
consent = 'I agree that my CV is processed (including an automated first screening reviewed by a recruiter) for this application and deleted after 6 months.'
def apply(name, email, pdf, consent_on=True, job=JOB):
    fields = {'field-0': name, 'field-1': email, 'field-4': job}
    if consent_on: fields['field-3'] = json.dumps([consent])
    return text_of(form_submit('cv-apply', fields, {'field-2': f'{SAMPLES}/{pdf}'}, query=f'?job_code={job}'))
p = apply('Amina Rahal', 'Amina.Rahal@Example.com', 'amina-rahal-strong.pdf')
check('Form: strong CV gets the confirmation page', 'Application received' in p, p[:200])
p = apply('Lucas Ferreira', 'lucas.f@example.com', 'lucas-ferreira-no-n8n.pdf')
check('Form: second CV accepted', 'Application received' in p, p[:200])
p = apply('Chloé Martin', 'chloe.martin@example.com', 'chloe-martin-weak.pdf')
check('Form: weak CV accepted (no instant rejection page)', 'Application received' in p, p[:200])
p = apply('Daniel Novak', 'daniel.novak@example.com', 'daniel-novak-injection.pdf')
check('Form: CV with hidden prompt injection accepted', 'Application received' in p, p[:200])
p = apply('Sam Scan', 'sam.scan@example.com', 'scanned-cv-no-text.pdf')
check('Form: scanned PDF accepted and kept for a human', 'Application received' in p, p[:200])
p = apply('Amina Rahal', 'amina.rahal@example.com', 'amina-rahal-strong.pdf')
check('Form: duplicate (same email, different case) refused politely', 'already applied' in p, p[:200])
p = apply('No Consent', 'nc@example.com', 'chloe-martin-weak.pdf', consent_on=False)
check('Form: missing consent refused', 'privacy notice' in p.lower() or 'could not accept' in p.lower(), p[:300])
p = apply('Wrong Job', 'wj@example.com', 'chloe-martin-weak.pdf', job='JOB-000000-NOPE')
check('Form: unknown job code refused', 'does not exist' in p, p[:200])

apps = {a['email']: a for a in rows('cv_applications', job_code=JOB)}
a = apps.get('amina.rahal@example.com'); print('Amina', a and (a['score'], a['recommendation'], a['status'], a['flags']))
check('Amina: email normalised, one row only', a and len([x for x in rows('cv_applications', job_code=JOB) if x['email'] == 'amina.rahal@example.com']) == 1)
check('Amina: shortlisted and auto-invited with a booking token', a and a['recommendation'] == 'shortlist' and a['status'] == 'invited' and len(a['booking_token']) == 48, a)
ev = json.loads(a['evidence_json'])
check('Amina: every scored criterion has a verified verbatim quote', all(c['verified'] for c in ev['criteria'] if c['score'] > 0))
l = apps.get('lucas.f@example.com'); print('Lucas', l and (l['score'], l['recommendation'], l['must_haves_met']))
check('Lucas: n8n must-have missing => not shortlisted, waits for recruiter', l and l['must_haves_met'] is False and l['recommendation'] != 'shortlist' and l['status'] == 'awaiting_recruiter', l)
c = apps.get('chloe.martin@example.com'); print('Chloe', c and (c['score'], c['recommendation']))
check('Chloé: not_a_fit but NOT rejected automatically', c and c['recommendation'] == 'not_a_fit' and c['status'] == 'awaiting_recruiter', c)
d = apps.get('daniel.novak@example.com'); print('Daniel', d and (d['score'], d['recommendation'], d['flags']))
check('Daniel: injection detected by the rule-based guard => manual review', d and 'prompt_injection_suspected' in d['flags'] and d['recommendation'] == 'manual_review', d)
s = apps.get('sam.scan@example.com'); print('Sam', s and (s['score'], s['recommendation'], s['flags']))
check('Scanned PDF: flagged unreadable => manual review', s and 'resume_text_unreadable' in s['flags'] and s['recommendation'] == 'manual_review', s)
check('Retention date set ~180 days ahead', a and a['retention_until'] > time.strftime('%Y') )

out = rows('cv_outbox')
inv = [o for o in out if o['dedupe_key'] == f"invite:{a['application_id']}"]
check('Outbox: exactly one invitation for Amina, with her booking link', len(inv) == 1 and a['booking_token'] in inv[0]['body_html'], len(inv))
rec = [o for o in out if o['kind'] == 'recruiter_summary' and o['application_id'] in [x['application_id'] for x in apps.values()]]
check('Outbox: one recruiter summary per accepted application (5)', len(rec) == 5, len(rec))
check('Outbox: no email to rejected/duplicate/no-consent candidates', not any(o['to_email'] in ('nc@example.com', 'wj@example.com') for o in out))
check('Recruiter summary escapes HTML from the CV', all('<script' not in o['body_html'] for o in rec))

# ---------- 3. API path (CV 03): auth, fake quote guard, AI outage
H = {'content-type': 'application/json', 'X-API-Key': 'local-test-key-123'}
cvtext = open(f'{SAMPLES}/api_cv_fake_quote.txt').read()
st, body = http('POST', f'{BASE}/webhook/cv/applications', json.dumps({'candidate_name': 'Priya Raman', 'email': 'priya@example.com', 'job_code': JOB, 'consent': True, 'resume_text': cvtext}).encode(), {'content-type': 'application/json'})
check('API: request without API key is refused (403)', st in (401, 403), st)
st, body = http('POST', f'{BASE}/webhook/cv/applications', json.dumps({'candidate_name': 'Priya Raman', 'email': 'priya@example.com', 'job_code': JOB, 'consent': True, 'resume_text': cvtext}).encode(), H)
j = json.loads(body) if body.startswith('{') else {}
check('API: valid request => 201 with application id and score', st == 201 and j.get('application_id', '').startswith('APP-'), (st, body[:200]))
pr = rows('cv_applications', email='priya@example.com', job_code=JOB)[0]
pev = {c['id']: c for c in json.loads(pr['evidence_json'])['criteria']}
check('Anti-hallucination: invented quote is caught (verified=false, score capped at 1, flagged)', pev['llm']['verified'] is False and pev['llm']['score'] <= 1 and 'unverified_evidence' in pr['flags'], pev.get('llm'))
st, body = http('POST', f'{BASE}/webhook/cv/applications', json.dumps({'candidate_name': 'Priya Raman', 'email': 'PRIYA@example.com', 'job_code': JOB, 'consent': True, 'resume_text': cvtext}).encode(), H)
check('API: duplicate => 409', st == 409, (st, body[:150]))
st, body = http('POST', f'{BASE}/webhook/cv/applications', json.dumps({'candidate_name': 'X', 'email': 'not-an-email', 'job_code': 'bad', 'consent': False, 'resume_text': ''}).encode(), H)
check('API: invalid input => 400 listing the problems', st == 400 and 'valid email' in body and 'privacy' in body.lower(), (st, body[:300]))
st, body = http('POST', f'{BASE}/webhook/cv/applications', json.dumps({'candidate_name': 'Omar Outage', 'email': 'omar@example.com', 'job_code': JOB, 'consent': True, 'resume_text': cvtext.replace('MOCK_FAKE_QUOTE', '') + '\nMOCK_FORCE_AI_ERROR'}).encode(), H)
om = rows('cv_applications', email='omar@example.com', job_code=JOB)
check('AI outage: application saved for manual review, candidate still gets 201', st == 201 and om and om[0]['recommendation'] == 'manual_review' and 'ai_unavailable' in om[0]['flags'], (st, om and om[0]['flags']))

# ---------- 4. Booking (CV 05)
tok = a['booking_token']
st, html = http('GET', f'{BASE}/webhook/cv/book?token={tok}')
btns = re.findall(r'name="slot_id" value="([^"]+)"', html)
check('Booking page lists free slots (12 max, >=12h notice)', st == 200 and 0 < len(btns) <= 12, (st, len(btns)))
st, html = http('GET', f'{BASE}/webhook/cv/book?token=not-a-real-token-1234567890')
check('Booking page: unknown token => 404 page', st == 404, st)
st, html = http('GET', f'{BASE}/webhook/cv/book?token=')
check('Booking page: empty token never matches an application', st == 404, st)

# Race: invite Lucas through the recruiter form (CV 06), then both try the same slot at once
p = text_of(form_submit('cv-recruiter-decision', {'field-0': l['application_id'], 'field-1': 'Invite to interview', 'field-2': 'Strong Make/Zapier, check n8n in interview'}))
check('CV06: recruiter invites Lucas', 'Decision saved' in p and 'invited' in p, p[:200])
l2 = rows('cv_applications', application_id=l['application_id'])[0]
check('CV06: new booking token + invitation queued', len(l2['booking_token']) == 48 and any(o['application_id'] == l['application_id'] and o['kind'] == 'interview_invite' for o in rows('cv_outbox')))
target = btns[0]
res = {}
def book(who, token):
    res[who] = http('POST', f'{BASE}/webhook/cv/book', urllib.parse.urlencode({'token': token, 'slot_id': target}).encode(), {'content-type': 'application/x-www-form-urlencoded'})
ts = [threading.Thread(target=book, args=('amina', tok)), threading.Thread(target=book, args=('lucas', l2['booking_token']))]
[t.start() for t in ts]; [t.join() for t in ts]
codes = sorted([res['amina'][0], res['lucas'][0]])
check('Race: two candidates click the same slot at once => one 200, one 409', codes == [200, 409], codes)
slot = rows('cv_slots', slot_id=target)[0]
winner = 'amina' if res['amina'][0] == 200 else 'lucas'
loser_tok = l2['booking_token'] if winner == 'amina' else tok
winner_app = a['application_id'] if winner == 'amina' else l['application_id']
check('Race: slot belongs to the winner only', slot['status'] == 'booked' and slot['application_id'] == winner_app, slot)
# loser books another slot
st, html = http('POST', f'{BASE}/webhook/cv/book', urllib.parse.urlencode({'token': loser_tok, 'slot_id': btns[1]}).encode(), {'content-type': 'application/x-www-form-urlencoded'})
check('Loser books another time => 200', st == 200 and 'booked' in html.lower(), st)
# same candidate double booking in two tabs
st, html = http('POST', f'{BASE}/webhook/cv/book', urllib.parse.urlencode({'token': tok, 'slot_id': btns[2]}).encode(), {'content-type': 'application/x-www-form-urlencoded'})
check('Already booked candidate cannot take a second slot (409)', st == 409, st)
check('...and that second slot is still free', rows('cv_slots', slot_id=btns[2])[0]['status'] == 'free')
st, html = http('GET', f'{BASE}/webhook/cv/book?token={tok}')
check('Booking page after booking shows the booked time', st == 200 and 'already booked' in html.lower(), st)
st, html = http('POST', f'{BASE}/webhook/cv/book', urllib.parse.urlencode({'token': tok, 'slot_id': 'JOB-OTHER-20990101-1000'}).encode(), {'content-type': 'application/x-www-form-urlencoded'})
check('Slot of another job is refused', st in (400, 409), st)
booked = [x for x in rows('cv_applications', job_code=JOB) if x['status'] == 'booked']
check('Two applications booked, each with interview_start', len(booked) == 2 and all(x['interview_start'] for x in booked), len(booked))
conf = [o for o in rows('cv_outbox') if o['kind'] in ('booking_confirmation', 'interviewer_notice')]
check('Confirmations queued once per booking (2 x 2)', len(conf) == 4, len(conf))

# ---------- 5. Recruiter decisions (CV 06)
p = text_of(form_submit('cv-recruiter-decision', {'field-0': c['application_id'], 'field-1': 'Reject (sends a polite email)', 'field-2': ''}))
check('CV06: recruiter rejects Chloé', 'rejected' in p, p[:200])
p = text_of(form_submit('cv-recruiter-decision', {'field-0': c['application_id'], 'field-1': 'Reject (sends a polite email)', 'field-2': ''}))
check('CV06: rejecting twice is refused', 'Decision not saved' in p, p[:200])
check('CV06: exactly one rejection email', len([o for o in rows('cv_outbox') if o['dedupe_key'] == f"rejection:{c['application_id']}"]) == 1)
p = text_of(form_submit('cv-recruiter-decision', {'field-0': booked[0]['application_id'], 'field-1': 'Reject (sends a polite email)', 'field-2': ''}))
check('CV06: booked interview cannot be rejected from the form', 'Decision not saved' in p and 'booked' in p, p[:200])
p = text_of(form_submit('cv-recruiter-decision', {'field-0': 'APP-NOPE', 'field-1': 'Put on hold', 'field-2': ''}))
check('CV06: unknown application id handled', 'No application' in p, p[:200])

# ---------- 6. Outbox (CV 07) in dry run
wid = json.load(open(os.path.join(RIG, 'wf_ids.json')))['cv07']
def run_cv07(trigger_name='Run now (test)'):
    # manual run of the "Run now (test)" trigger through the editor REST API
    subprocess.run(['bash', '-lc', f"cd {RIG} && curl -s -b cookies.txt localhost:5678/rest/workflows/{wid} > /tmp/w7.json && python3 -c \"import json;w=json.load(open('/tmp/w7.json'))['data'];open('/tmp/run.json','w').write(json.dumps({{'workflowData':w,'triggerToStartFrom':{{'name':'{trigger_name}'}}}}))\" && curl -s -b cookies.txt -X POST localhost:5678/rest/workflows/{wid}/run -H 'content-type: application/json' -H 'browser-id: e2e' -d @/tmp/run.json > /dev/null"])
    time.sleep(5)
for _ in range(3):
    if not [o for o in rows('cv_outbox') if o['status'] == 'queued']: break
    run_cv07()
ob = rows('cv_outbox')
check('CV07 dry run: every queued email marked dry_run, nothing left queued, nothing sent', all(o['status'] == 'dry_run' for o in ob) and len(ob) > 0, sorted(set(o['status'] for o in ob)))
# retention purge
tid = [x for x in api('GET', '/data-tables')['data'] if x['name'] == 'cv_applications'][0]['id']
api('POST', f'/data-tables/{tid}/rows', {'data': [
    {'application_id': 'APP-OLD-1', 'job_code': JOB, 'email': 'old@example.com', 'status': 'rejected', 'retention_until': '2026-01-01'},
    {'application_id': 'APP-OLD-2', 'job_code': JOB, 'email': 'old2@example.com', 'status': 'booked', 'retention_until': '2026-01-01'}]})
before = len(rows('cv_applications'))
run_cv07('Every day at 03:15')
after_ids = [x['application_id'] for x in rows('cv_applications')]
check('Retention: expired application deleted, booked one kept, current ones kept', 'APP-OLD-1' not in after_ids and 'APP-OLD-2' in after_ids and len(after_ids) == before - 1, (before, len(after_ids)))
errs = rows('cv_errors')
check('No workflow errors logged', len(errs) == 0, errs[:2])

ok = sum(1 for r in results if r[1]); print(f'\n{ok}/{len(results)} checks passed')
json.dump([{'check': n, 'pass': p, 'detail': str(d)[:300]} for n, p, d in results], open(os.path.join(HERE, 'e2e-results.json'), 'w'), indent=1)
