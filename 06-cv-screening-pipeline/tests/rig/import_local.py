import os, sys, json
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
RIG = os.environ.get('N8N_RIG', os.path.expanduser('~/n8n-local'))
from setup_tables import api
# WARNING: this script deletes every workflow on the LOCAL test instance first.
FILES={'cv00':'00-error-logger.json','cv01':'01-job-setup.json','cv02':'02-application-form.json','cv03':'03-application-api.json','cv04':'04-screening-engine.json','cv05':'05-interview-self-booking.json','cv06':'06-recruiter-decisions.json','cv07':'07-email-outbox-retention.json'}
creds=json.load(open(os.path.join(RIG, 'creds.json')))
BASE='http://localhost:5678'
import time
for w in api('GET','/workflows?limit=100').get('data',[]):
    api('POST',f"/workflows/{w['id']}/deactivate")
time.sleep(3)
for w in api('GET','/workflows?limit=100').get('data',[]):
    for i in range(10):
        d=api('DELETE',f"/workflows/{w['id']}")
        if 'error' not in d: break
        time.sleep(2)
existing={}
ids={}
order=['cv00','cv04','cv01','cv02','cv03','cv05','cv06','cv07']
for key in order:
    w=json.load(open(os.path.join(HERE, '..', '..', 'workflows', FILES[key])))
    for n in w['nodes']:
        if n['type']=='@n8n/n8n-nodes-langchain.openAi':
            n['credentials']={'openAiApi':{'id':creds['openai'],'name':'OpenAI (local mock)'}}
        if n['type']=='n8n-nodes-base.webhook' and n['parameters'].get('authentication')=='headerAuth':
            n['credentials']={'httpHeaderAuth':{'id':creds['header'],'name':'CV intake API key'}}
        if n['type']=='n8n-nodes-base.emailSend':
            n['credentials']={'smtp':{'id':creds['smtp'],'name':'Recruiting SMTP'}}
        if n['type']=='n8n-nodes-base.googleCalendar':
            n['credentials']={'googleCalendarOAuth2Api':{'id':creds['gcal'],'name':'Google Calendar (recruiting)'}}
        if n['type']=='n8n-nodes-base.executeWorkflow':
            n['parameters']['workflowId']['value']=ids['cv04']
        if n['type']=='n8n-nodes-base.formTrigger' and n['parameters'].get('authentication')=='n8nUserAuth':
            n['parameters']['authentication']='none'  # LOCAL TEST ONLY: n8n login flow cannot be scripted with curl
        if n['name']=='Settings':
            for a in n['parameters']['assignments']['assignments']:
                if a['name']=='public_webhook_base': a['value']=BASE+'/webhook'
                if a['name']=='public_form_base': a['value']=BASE+'/form'
    settings={'executionOrder':'v1','timezone':'Europe/Paris'}
    if key!='cv00' and 'cv00' in ids: settings['errorWorkflow']=ids['cv00']
    if w['name'] in existing:
        api('POST',f"/workflows/{existing[w['name']]}/deactivate")
        api('DELETE',f"/workflows/{existing[w['name']]}")
    r=api('POST','/workflows',{'name':w['name'],'nodes':w['nodes'],'connections':w['connections'],'settings':settings})
    if 'id' not in r: print('ERR',key,r); continue
    ids[key]=r['id']
    a=api('POST',f"/workflows/{r['id']}/activate")
    print(key, r['id'], 'active' if a.get('active') else a)
json.dump(ids,open(os.path.join(RIG, 'wf_ids.json'),'w'))
