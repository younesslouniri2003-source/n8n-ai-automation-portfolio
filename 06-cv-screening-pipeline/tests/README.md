# Tests

| File | What it is |
|---|---|
| `e2e.py` | 52 end-to-end checks against a **local** n8n with the exported workflows: forms, API, screening, anti-hallucination, AI outage, booking race, recruiter decisions, outbox dry run, retention purge. |
| `mock-openai.mjs` | A small OpenAI Responses API mock (port 8787). It returns a rubric that includes an unfair "age" criterion (to test the fairness filter), keyword-based scores, an invented quote when the CV contains `MOCK_FAKE_QUOTE`, and a 500 error when it contains `MOCK_FORCE_AI_ERROR`. |
| `e2e.log`, `e2e-results.json` | Output of the last run: **52/52 passed** (n8n 2.50.8, Node 24). |
| `live-cloud-results.md` | The live run in n8n Cloud with the real model. |
| `rig/` | Scripts for the local n8n: `start.sh`, `setup_tables.py` (creates the 5 Data Tables through the public API), `import_local.py`, `compile.cjs` (SDK code → JSON). |

## Run it

1. Install n8n 2.x locally in a folder (default `~/n8n-local`, or set `N8N_RIG`), create the owner account and a public API key, and save the key to `$N8N_RIG/apikey`.
2. Start n8n with `rig/start.sh`. It sets `NODE_FUNCTION_ALLOW_BUILTIN=crypto`, which the booking tokens need.
3. Start the mock: `node mock-openai.mjs`.
4. Create four dummy credentials (OpenAI pointing at `http://localhost:8787/v1`, Header Auth `X-API-Key`, SMTP, Google Calendar) and write their ids to `$N8N_RIG/creds.json` as `{"openai": "...", "header": "...", "smtp": "...", "gcal": "..."}`.
5. `python3 rig/setup_tables.py`, then `python3 rig/import_local.py` (**it deletes every workflow on that local instance first**), then `python3 e2e.py`.

`import_local.py` switches the two recruiter forms from "n8n user login" to "no auth", **for local testing only**, because the login redirect cannot be scripted with curl.
