# AI Lead Enrichment & Outreach (n8n + Firecrawl + GPT-5-mini)

An inbound-lead pipeline that **researches every new lead from their own website, scores them against an ideal customer profile, and writes a personalized first email that a human approves before anything is sent.**

- Leads arrive from an **n8n Form**, a **webhook** (CRM, website, Typeform, Zapier...) or a built-in **demo list**.
- They are cleaned, validated and **de-duplicated** (inside the batch and against everyone already processed).
- **Firecrawl** reads the company website as clean markdown.
- **GPT-5-mini** returns structured research: summary, industry, size, automation opportunities, personalization hooks and 0-10 sub-scores. The **final score is computed in code**, so it is explainable and tunable.
- Every personalization hook must come with a **word-for-word quote from the website**. Quotes that aren't really on the page are dropped. No verified hook, no draft.
- Hot and warm leads get a **short personalized email**, checked by deterministic guardrails (length, placeholders, invented numbers, opt-out line, first name, hook really used).
- A **separate sender workflow** only sends rows a human set to `approved`, with a daily cap, a row lock against double-sends and **dry run on by default**.

Built as three n8n workflows and two n8n data tables. Fictional seller: **Flowline Automation**, a small automation agency.

---

## 1. The problem

Inbound leads go cold because nobody has time to research them. A sales rep opens the website, guesses whether the company fits, writes an email from a template, and the "personalization" is the company name. Fully automated AI outreach has the opposite problem: it invents facts ("congrats on your Series B!") and sends them to real people.

This system:

- answers **"is this lead worth my time?"** within a minute of the form being submitted, with a score and the reasons,
- turns the website into **2-3 verifiable facts** the rep can use, with the exact quote as proof,
- drafts an email that **only uses those facts**, and flags anything suspicious for review instead of hiding it,
- keeps a **human in control** of every send, and can never email the same lead twice by accident.

## 2. Architecture

```
 ┌──────────── LE 01 · Lead Intake, Enrichment & Scoring ─────────────────────────────────┐
 Form "Talk to us" ─┐
 POST /le-new-lead ─┼─▶ Settings & ICP ─▶ Normalize & validate ─▶ Valid? ── no ─▶ rejected (not stored)
 Demo leads (6)  ───┘   (offer, ICP,      (email, website→domain,   │ yes
                         thresholds)       free-mail, batch dedupe) ▼
                                         Skip already processed (le_leads, by email)
                                                     ▼
                              Has website? ── yes ─▶ Firecrawl scrape (markdown, continue on error)
                                     │ no                    ▼
                                     └──────────▶ Build research context (prompt + website text)
                                                             ▼
                                   GPT-5-mini: research & sub-scores  (strict JSON schema)
                                                             ▼
                      Validate & score: weighted score, penalties, hook quote verification, tier
                                ├─ hot/warm + ≥1 verified hook ─▶ GPT-5-mini: draft email ─▶ guardrails
                                │                                     ├─ pass → draft_ready
                                │                                     └─ fail → needs_review (+ reasons)
                                └─ otherwise → nurture / disqualified / needs_review
                                                             ▼
                                          Save lead (upsert by email) → le_leads
 └─────────────────────────────────────────────────────────────────────────────────────────┘

        Human: opens le_leads, reads/edits the draft, sets status = approved

 ┌──────────── LE 02 · Send Approved Outreach (weekdays 09:30) ───────────────────────────┐
 Send settings (dry_run, daily_cap) ─▶ Get approved (oldest first, ≤ cap) ─▶ Contactable?
   ─▶ LOCK row (status approved → sending) ─▶ dry_run? ── yes ─▶ sent_dry_run
                                                 └── no ─▶ Gmail send ─▶ sent (message id)
                                                                 └─ error ─▶ send_failed (reason)
 └─────────────────────────────────────────────────────────────────────────────────────────┘

 LE 00 · Error Logger: Error Trigger ─▶ le_errors (set as error workflow of LE 01 and LE 02)
```

### Lead status machine

```
 drafting → draft_ready ──(human)──▶ approved → sending → sent / sent_dry_run / send_failed
         └→ needs_review ──(human fixes draft)──▶ approved
 nurture · disqualified   (never emailed automatically)
```

### Key design decisions

| Decision | Why |
|---|---|
| **LLM gives sub-scores, code computes the score** | `score = 0.7 × fit + 0.3 × intent`, with fit = industry 25% + size 20% + role 30% + need 25%. Penalties: personal email −10, website unreadable −10, disqualified → capped at 20. A rep can read exactly why a lead is 66 and not 75, and thresholds live in one Settings node. |
| **Quote-verified personalization** | The model must return each hook with a 5-25 word quote copied from the website. Code checks the quote really appears in the scraped text (normalized). Invented facts are dropped and logged in `score_reasons`. |
| **No verified hook → no draft** | A hot lead whose website couldn't be read goes to `needs_review` instead of getting a generic email. In the test run that's exactly what happened to the lead with a dead domain. |
| **Deterministic draft guardrails** | Word count, subject length, leftover `[placeholders]`, percentages / "guarantee" / "10x" claims, missing opt-out line, missing first name, hook not from the verified list. Each failure is written to `draft_issues`. |
| **Human approval as a status, not a chat message** | The approval queue is just the `le_leads` table filtered on `draft_ready`. No extra app, and the reviewer can edit subject and body before approving. |
| **Sender is a separate workflow with a lock** | `approved → sending` is an update filtered on `id` **and** `status = approved`, done before the send. A re-run or an overlapping run finds nothing to lock. Failed sends are never retried automatically. |
| **Idempotent intake** | Email is the key. `rowNotExists` skips anyone already in `le_leads`, and the save is an upsert. Re-submitting the form or replaying the webhook never creates a second lead or a second draft. |
| **Webhook responds immediately** | Research takes 10-40 s. The webhook returns at once so CRMs and form tools don't time out. |
| **Safe defaults** | `dry_run = true`, daily cap 20, `do_not_contact` respected, opt-out line in every email, demo leads use `@example.com` addresses. |

## 3. Workflows

| File | Workflow | Trigger | Purpose |
|---|---|---|---|
| `workflows/00-error-logger.json` | LE 00 · Error Logger | Error Trigger | Stores failed production executions in `le_errors`. |
| `workflows/01-lead-intake-enrichment-scoring.json` | LE 01 · Lead Intake, Enrichment & Scoring | Form, Webhook `POST /webhook/le-new-lead`, Manual (demo) | Normalize, dedupe, scrape, research, score, draft, save. 20 nodes. |
| `workflows/02-send-approved-outreach.json` | LE 02 · Send Approved Outreach | Schedule (Mon-Fri 09:30), Manual | Sends approved drafts, dry run by default. 12 nodes. |

### Data tables

**`le_leads`** (one row per email): `email`, `status`, `first_name`, `last_name`, `company`, `role`, `website`, `domain`, `source`, `lead_message`, `score` (number), `tier`, `fit_score` (number), `intent_score` (number), `confidence`, `score_reasons`, `industry`, `company_size`, `company_summary`, `hooks_json`, `research_source`, `email_subject`, `email_body`, `draft_issues`, `do_not_contact` (boolean), `enriched_at` (date), `sent_at` (date), `message_id`, `last_error`.

**`le_errors`**: `workflow_name`, `failed_node`, `message`, `execution_id`, `execution_url`, `mode`.

### Node notes (LE 01)

| Node | Type | What it does |
|---|---|---|
| Settings & ICP | Set | One `cfg` object: seller, offer, ICP (industries, size, roles, disqualifiers), hot/warm thresholds (75/50), max words (120), opt-out line. The only place to edit for a new business. |
| Normalize & validate | Code (all items) | Accepts form, webhook (`body.*`, camelCase or snake_case) and demo shapes. Lowercases email, regex-validates it, derives the website from a company email domain when none is given (never from Gmail/Outlook...), parses the host without `URL` (not available in the Code sandbox), flags batch duplicates. |
| Skip already processed | Data table · rowNotExists | Lets through only emails not yet in `le_leads`. |
| Scrape website (Firecrawl) | Firecrawl · Scrape | Markdown, main content only, ads blocked, 30 s timeout, 2 tries, **continue on error** so a dead site doesn't stop the lead. |
| Build research context | Code (per item) | Cleans markdown (links, images, symbols), caps it at 6,000 chars, builds the system instructions and the lead message. |
| Research & score lead | OpenAI · Response (gpt-5-mini) | Strict `json_schema` output, low reasoning effort, 2 tries, continue on error. |
| Validate & score | Code (per item) | Parses the model JSON (also handles fences / failures), computes the score and tier, verifies hook quotes, chooses the status and prepares the draft prompt. |
| Draft outreach email | OpenAI · Response (gpt-5-mini) | Strict schema `{subject, body, hook_used}`. Only sees the lead, the summary, the **verified** hooks and the opportunities. |
| Check draft guardrails | Code (per item) | The checks listed above → `draft_ready` or `needs_review`. |
| Save lead | Data table · Upsert | Matches on `email`, auto-maps the record. |

## 4. Setup

1. **Data tables**: create `le_leads` and `le_errors` with the columns above (Overview → Data tables).
2. **Import** the three JSON files (Workflows → Import from file).
3. In every Data table node, pick your tables (the export contains `REPLACE_WITH_..._TABLE_ID`).
4. **Credentials**:
   - OpenAI on both GPT nodes (on n8n Cloud, the AI gateway credits work without a key).
   - Firecrawl on the scrape node (gateway credits on n8n Cloud, or a Firecrawl API key).
   - Gmail OAuth2 on *Send email (Gmail)* in LE 02, only when you turn dry run off.
5. **Error workflow**: publish LE 00, then set it as the error workflow of LE 01 and LE 02 (n8n only accepts a published error workflow).
6. Edit **Settings & ICP** for your business, and **Send settings** (`dry_run`, `daily_cap`, sender name) in LE 02.

## 5. Demo script (2 minutes)

1. Open LE 01, click **Execute workflow** on *Run demo leads*. Six leads go in.
2. Watch the canvas: 2 are rejected (invalid email, duplicate in batch), 4 are researched.
3. Open `le_leads`: Mara (Allbirds) is **hot 93** with three website quotes, Tom (Plausible) is **warm 66** with a draft that opens on "team of 11, bootstrapped and profitable", Lena (dead domain) is **hot 90 but `needs_review`**: no verified hook, so no generic email.
4. Run it again: nothing new is processed (dedupe).
5. Set Mara's row to `approved`, run LE 02 with *Run now (test)*: the row becomes `sent_dry_run` with `dry-run-<execution id>`. Nothing is emailed.

## 6. Test log

Everything below was run on n8n Cloud (`gpt-5-mini` and Firecrawl through the n8n AI gateway) on 2026-12-09. No email was sent: Gmail is not connected and dry run is on.

| # | Test | Result |
|---|---|---|
| 1 | Demo run, 6 leads (exec 50) | ✅ 2 rejected with reasons (`invalid email`, `duplicate in this batch`), 4 researched. Firecrawl read allbirds.com and plausible.io; the non-existent domain fell back to `website_failed` without stopping the run. |
| 2 | Scoring + hook verification | ✅ Allbirds lead: fit 90, intent 100 → **93 hot**, 3 verified quotes. Plausible: fit 90, intent 10 (no message) → **66 warm**. Student with Gmail: **disqualified**, score 0. Dead domain: **90 hot, confidence low → `needs_review`**, no draft. |
| 3 | Drafts + guardrails | ✅ Both drafts passed all checks (`draft_ready`): under 120 words, first name, opt-out line, opener built on a verified quote ("team of 11, bootstrapped and profitable"). |
| 4 | Cross-run dedupe (execs 50, 57) | ✅ Leads already in `le_leads` are skipped on the next run, no extra LLM calls. |
| 5 | Webhook path (exec 56) | ✅ camelCase payload (`firstName`, `job_title`) normalized; Outlook address → no website guessed → `needs_review`, 63 warm. |
| 6 | Sender, dry run (exec 53) | ✅ 2 approved test rows: the `do_not_contact` row was filtered out, the other was locked (`sending`) then marked `sent_dry_run` with `message_id = dry-run-53`. Partial updates left all other columns intact. |
| 7 | Sender re-run (exec 54) | ✅ No approved contactable rows left → nothing locked, nothing sent. |
| 8 | Offline unit tests `node --test tests/*.test.mjs` | ✅ 6/6: normalization, scoring math, fake-quote rejection, model failure, disqualification, penalties, guardrails (placeholder, claim, opt-out, fake hook, greeting). The tests read the code straight from the exported JSON. |
| 9 | Bug found and fixed | `new URL()` is not available in the n8n Code sandbox, so the first run flagged every website as invalid. Replaced with a regex host parser (exec 49 → 50). |

**Not verified**: a real Gmail send and the `send_failed` branch (no Gmail credential, by design), the Form trigger through a real browser submission (same code path as the webhook, which was tested), and the Error Logger firing (it only fires for production executions of published workflows).

## 7. Cost per lead (estimate, not measured)

| Step | Approx. |
|---|---|
| Firecrawl scrape (1 page) | 1 Firecrawl credit |
| Research call (~2.5k tokens in, ~700 out, gpt-5-mini) | < $0.01 |
| Draft call (hot/warm only, ~1k in, ~300 out) | < $0.005 |
| **Total** | **≈ 1 cent + 1 scrape credit per lead** |

Leads without a website skip Firecrawl; already-processed leads cost nothing.

## 8. Limitations and next steps

- Only the **homepage** is read. Size is often `unknown` (Allbirds came out as "unknown" although it is a large brand). Next step: also scrape `/about` and `/careers`, or add a firmographics API (Apollo, Clearbit-style) behind the same `Build research context` node.
- The model's sub-scores are still a judgement call: a lead whose website can't be read can still score "hot" from their message alone. The `confidence` column and `needs_review` status make this visible, they don't fix it.
- A `do_not_contact` row that is also `approved` stays `approved` (it is skipped every run). A reply/unsubscribe handler that sets `do_not_contact` from inbound email is the natural next workflow.
- Approval happens in the data table UI. A Slack or email "Approve / Edit / Skip" card would be faster for a team.
- No follow-up sequence yet (day 3 / day 7). It would reuse the same lock + dry-run pattern with a `step` column.
- Before sending real emails: use a dedicated sending domain with SPF/DKIM/DMARC, keep volume low, and check the rules for cold outreach where you operate (GDPR / PECR in Europe, CAN-SPAM in the US).
