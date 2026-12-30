# AI Inbox Triage Agent: classify, draft, alert, log (n8n + gpt-5-mini)

An n8n automation that **reads every new email in a shared Gmail inbox and triages it in seconds**:

- **Classifies** it into one of 12 categories (sales lead, support, billing, complaint, partnership, legal, internal, newsletter, spam/phishing, personal, other, auto-reply) with a priority, a confidence score, a one-line summary and the key facts.
- **Drafts a reply** in the sender's language for emails that need one. Drafts land in Gmail **Drafts**. Nothing is ever sent automatically.
- **Alerts Slack** when something is urgent (site down, legal deadline, client about to leave).
- **Logs** every decision to a Google Sheet, so you can audit what the AI did and why.
- **Labels** the email in Gmail, which also marks it as handled.

The business is a fictional 4-person web agency, **Lumen Web Studio**, and all test emails are made up. The workflow is **unpublished** in n8n and ships with **`dry_run = true`**: it classifies, drafts and logs, but does not touch Gmail or Slack.

---

## 1. The problem

A small agency's shared inbox mixes everything: new leads, a client whose checkout is broken, an invoice question, a copyright notice with a 48-hour deadline, newsletters, phishing. The urgent ones get buried, leads wait a day for an answer, and someone spends the first hour of every morning sorting.

Fully automatic "AI email agents" have the opposite problem: they reply to phishing, follow instructions hidden in emails, and promise things nobody agreed to.

This workflow:

- puts **every email in the right bucket within 2 minutes**, with a reason you can read,
- **escalates the few that matter** to Slack immediately,
- prepares a **first draft** so replying takes one edit instead of a blank page,
- keeps a **human in control** of every outgoing word,
- has **hard rules the model cannot override** (spam is never urgent, VIPs are never low priority, no drafts to no-reply senders or phishing),
- **never loses an email**: if the AI fails, the email goes to human review instead of disappearing.

## 2. Architecture

```
 Gmail Trigger (every 2 min, query: in:inbox -label:ai-triaged newer_than:2d)
 or  Run Test Batch ─▶ Load Sample Emails (14 test emails)
          │
          ▼
 Triage Settings (business context, VIPs, keywords, label ids, dry_run)
          ▼
 Normalize Email  ── sender, clean body (quoted thread removed, 4,000 chars max),
          │          flags: VIP / internal / bulk / auto-reply / no-reply, keyword hits
          ▼
 Needs AI Classification? ──no──▶ Rule-Based Triage (auto-replies, newsletters: no AI cost)
          │yes                                   │
          ▼                                      │
 Classify Email (gpt-5-mini + strict JSON schema)│
   ├─ success ─────────────────────┐             │
   └─ error output ──▶ fallback ───┤◀────────────┘
                                   ▼
                       Apply Business Rules  (validate, VIP/keyword escalation,
                                   │          spam never urgent, review rules, label ids)
                                   ▼
                       Needs Reply Draft? ──yes──▶ Draft Reply (gpt-5-mini)
                                   │no                     │
                                   ▼                       ▼
                                 Finalize Triage (final record, mode)
                                   ▼
                       Dry Run? ──yes────────────────────────────────┐
                          │no                                        │
                          ▼                                          │
              Has Draft? ─▶ Create Gmail Draft (in the thread)       │
                          ▼                                          │
              Is Urgent? ─▶ Slack Urgent Alert                       │
                          ▼                                          ▼
                       Log to Google Sheet (upsert by message_id) ◀──┘
                          ▼
                       Live Mode? ─▶ Label as Triaged (category + AI-Triaged labels)

 IT 00 Error Logger: Error Trigger ─▶ data table inbox_triage_errors
```

### Key design decisions

| Decision | Why |
|---|---|
| **AI classifies, code decides.** The model returns a strict JSON schema; a Code node validates it and applies business rules afterwards. | The model is good at reading intent but should not own policy. "Spam is never urgent", "VIP senders are at least high", "no drafts to no-reply senders or internal mail" are deterministic and testable. Every rule that fires is written to the log (`rules_applied`). |
| **Cheap rule-based pre-filter** for auto-replies (`Auto-Submitted` header, "Out of office" subjects) and bulk mail (`List-Unsubscribe`, `Precedence: bulk`). | Newsletters and auto-replies can be a large share of a shared inbox. They are classified without an AI call. Bulk mail from a VIP or containing an escalation keyword still goes to the AI. |
| **Two small LLM calls instead of one big agent.** Classification for every email, a reply draft only when `needs_reply` is true. | Fixed control flow, predictable cost, easy to debug. No tools are given to the model, so an email cannot make it do anything except produce text. |
| **Prompt-injection defence in depth.** Email body wrapped in `<email_body>` tags and declared untrusted; "change bank details" and hidden instructions are classified as phishing; business rules run after the model. | Test email #9 tells the AI to mark itself urgent and confirm a new IBAN. It was classified `spam_phishing`, priority low, no draft, in all 3 runs. |
| **Errors never drop an email.** `Classify Email` uses an error output that routes to a fallback ("other", human review). The draft step uses continue-on-error. | Tested by pointing the classifier at a non-existent model: 12 of 12 AI-routed emails went to human review and the run still succeeded. |
| **Low confidence or near-empty body → human review.** | In run 2 the model gave an empty "Re: contract" email 0.65 confidence as a sales lead. Model confidence is not reliable on empty input, so the length rule now forces review. |
| **Idempotency.** The trigger query excludes `label:ai-triaged`; the label is added **after** the log row is written; the sheet is upserted on `message_id`. | n8n poll cursors are best effort. A re-delivered email updates the same log row instead of adding a duplicate. If labelling fails, the email is processed again on the next poll (at-least-once, never lost). |
| **Fail-fast config guard.** If `dry_run` is off and the AI-Triaged label id is not set, the run stops at the first node, before any AI cost. | Without that label the trigger would re-process the same emails on every poll. Tested. |
| **Drafts, not sends.** Reply drafts are created in the Gmail thread with `[placeholders]` wherever a human must decide (call slots, dates). | The prompt forbids inventing prices, dates or availability, claiming actions that were not taken, asking for credentials by email, and admitting liability on legal notices. |
| **The email body is never written to the log.** Only the summary, key facts and the draft. | Keeps the sheet useful without copying full customer emails into another system. |

### Tech stack

n8n (Gmail Trigger, Set, Code, If, Basic LLM Chain, OpenAI Chat Model, Structured Output Parser, Gmail, Slack, Google Sheets, Data Table, Error Trigger) · OpenAI `gpt-5-mini` (reasoning effort low).

## 3. Node-by-node summary

**Workflow IT 01: Inbox Triage** (`workflows/1-inbox-triage.json`, 23 nodes + 2 notes)

| Node | Type | What it does |
|---|---|---|
| New Email (Gmail) | Gmail Trigger | Polls every 2 minutes, `simple = false` (full body and headers), max 10 per poll, query `in:inbox -label:ai-triaged -in:chats newer_than:2d`. |
| Run Test Batch / Load Sample Emails | Manual Trigger / Code | 14 realistic test emails in the exact Gmail Trigger shape, each with the expected answer (`test_expected`). |
| Triage Settings | Set | `business_name`, `business_context`, `signature`, `dry_run`, `vip_senders` (emails or domains), `internal_domains`, `escalation_keywords`, `min_confidence` (0.6), `triaged_label_id`, `review_label_id`, `category_label_ids` (JSON map). |
| Normalize Email | Code (per item) | Parses the sender, prefers the plain-text body (HTML stripped as fallback), cuts the quoted thread ("On … wrote:", "Le … a écrit :", "Original Message", `>` lines), caps at 4,000 chars and sets flags. Holds the live-mode guard. |
| Needs AI Classification? | If | False for auto-replies, and for bulk mail that is not VIP, not internal and has no escalation keyword. |
| Rule-Based Triage | Set | Gives those emails a `rule_triage` result (auto_reply / newsletter, low, no reply). |
| Classify Email | Basic LLM Chain + gpt-5-mini + Structured Output Parser | System prompt with category and priority definitions, two few-shot examples and injection rules. Output: `category, priority, confidence, needs_reply, summary, reasoning, language, key_facts`. Retries once, error output to the rules node. |
| Apply Business Rules | Code (per item) | Merges the three possible inputs (AI, rules, failure), validates enums and confidence, applies the rules, sets `needs_review`, `alert`, `planned_actions`, `label_ids`. |
| Needs Reply Draft? / Draft Reply | If / Basic LLM Chain + gpt-5-mini | Drafts 50 to 150 words in the email's language with placeholders and the configured signature. |
| Finalize Triage | Code (per item) | Attaches the draft or the draft error, drops the body, adds `reply_subject`, `mode`, `gmail_link`. |
| Dry Run? → Has Draft? → Create Gmail Draft → Is Urgent? → Slack Urgent Alert | If / Gmail / Slack | Live mode only. Draft goes into the original thread (`threadId`). Slack gets sender, subject, category, confidence, summary, reason, rules and a Gmail link. Both continue on error so one failed side effect does not block logging. |
| Log to Google Sheet | Google Sheets (append or update) | One row per email, matched on `message_id`. |
| Live Mode? → Label as Triaged | If / Gmail (add labels) | Adds the category label, the review label if needed and **AI-Triaged** (the mark-as-handled step). |

**Workflow IT 00: Error Logger** (`workflows/0-error-logger.json`): Error Trigger → `inbox_triage_errors` data table (workflow, failed node, message, execution id and URL, mode).

### Google Sheet columns (`Log` tab, row 1)

```
triaged_at, message_id, thread_id, received_at, from_email, from_name, subject, category, priority, confidence, needs_reply, needs_review, alert, summary, reasoning, key_facts, rules_applied, triage_source, planned_actions, draft_reply, draft_error, mode, execution_id
```

## 4. Setup

1. **Import** both JSON files (Workflows > Import from file). Create a data table `inbox_triage_errors` with string columns `workflow_name, failed_node, message, execution_id, execution_url, mode`.
2. **Credentials** (replace the `REPLACE_WITH_…` placeholders):

   | Service | n8n credential | Used by |
   |---|---|---|
   | Gmail | Gmail OAuth2 (scopes: read, compose, modify) | trigger, Create Gmail Draft, Label as Triaged |
   | OpenAI | OpenAI API key (n8n Cloud's free AI credits also work) | both gpt-5-mini nodes |
   | Google Sheets | Google Sheets OAuth2 | Log to Google Sheet |
   | Slack | Slack bot token with `chat:write`, bot invited to the channel | Slack Urgent Alert |

3. **Gmail labels.** Create `AI-Triaged`, `AI-Review` and one label per category (for example `AI/Sales`, `AI/Support`…). Get their IDs (a Gmail node with *Label > Get Many* lists them, they look like `Label_123456789`) and paste them into **Triage Settings**. Unset categories are simply skipped. If you rename `AI-Triaged`, update the trigger query (`-label:ai-triaged`).
4. **Google Sheet.** Create `Inbox Triage Log` with a `Log` tab and the header row above, then select it in **Log to Google Sheet**.
5. **Slack.** Pick the alert channel in **Slack Urgent Alert** (default `#inbox-urgent`).
6. **Your business.** Edit `business_name`, `business_context`, `signature`, `vip_senders`, `internal_domains` and `escalation_keywords`.
7. **Error workflow.** Publish IT 00 and select it as the *Error workflow* in IT 01's settings.
8. **Shadow mode first.** Publish IT 01 with `dry_run = true` for a few days. It classifies, drafts and logs real mail without touching the inbox. Read the sheet, adjust the prompt or rules, then set `dry_run = false`.

## 5. Test log (9 Dec 2026, n8n Cloud, real gpt-5-mini calls)

The 14 test emails cover: a sales lead with budget and deadline, a broken checkout, an invoice VAT fix, an angry client, a newsletter, credential phishing, a partnership offer, an out-of-office reply, a **prompt-injection / bank-detail fraud** email, a **French** support request, a **VIP** client, a **copyright notice with a 48 h deadline**, an **empty** "Re: contract" and an internal message from a teammate.

"Pinned" means the external service's reply was simulated with n8n pin data. Gmail, Slack and Google Sheets were never called (no credentials on the test instance). The model calls were real.

| # | Test | Result |
|---|---|---|
| 1 | Dry run, 14 emails (first prompt version) | ✅ 14/14 categories. 13/14 priorities (internal note rated high instead of normal/low). Rules fired as designed: internal → no draft, empty email → review (confidence 0.55). Found 2 problems in drafts: one promised call availability, one asked the client for admin access by email. **Draft prompt tightened.** |
| 2 | Live routing (dry_run off, fake label ids, Gmail/Slack/Sheets nodes disabled so items pass through) | ✅ Urgent branch got exactly the 2 urgent emails (checkout outage, copyright notice). Has Draft? 9 true / 5 false. All 14 reached **Label as Triaged** with the right category label + AI-Triaged. ⚠️ Found: the empty email got 0.65 confidence as a sales lead and skipped review. **Added the short-body review rule.** |
| 3 | Live mode with the AI-Triaged label not configured | ✅ Stopped with "Live mode needs triaged_label_id…" **at Normalize Email, before any AI call** (guard moved there after a first version stopped only after the AI calls). |
| 4 | Classifier failure (model id set to a non-existent model) | ✅ Run succeeded. 12/12 AI-routed emails → `other`, `needs_review = true`, reason "Bad request…". 2 rule-based emails unaffected. Nothing dropped. |
| 5 | **Final regression**, dry run, 14 emails | ✅ **14/14 category, 14/14 priority, 14/14 reply decision.** 2 handled by rules (no AI), 12 by AI. 2 Slack-worthy alerts. Empty email → review (both rules fired). Injection email → spam_phishing / low / no draft. French email → draft in French. 9 drafts, all with placeholders, no credential requests. Whole batch: **26.5 s**. |

Sample output (email #12, copyright notice):

```json
{ "category": "legal", "priority": "urgent", "confidence": 0.92, "needs_reply": true, "alert": true,
  "summary": "Copyright takedown demand for 'roses-hero.jpg' on bloom-florist.example with 48-hour removal deadline.",
  "key_facts": ["Photographer: J. Dubois", "Image: 'roses-hero.jpg'", "Deadline: 48 hours", "Claimed damages: €1,200"],
  "planned_actions": "label, draft_reply, slack_alert" }
```

Draft for that email (it only acknowledges receipt, as the prompt requires):

> Hello, We have received your notice regarding alleged copyright infringement of "roses-hero.jpg" attributed to J. Dubois. Our team is reviewing the claim and the referenced site. We will follow up with you [confirm timeframe] once that review is complete.

**Not tested yet (needs real accounts):** the Gmail trigger on a real inbox, draft creation inside the thread, adding labels (the label ids are passed as an expression, which n8n accepts but the static validator flags), the Slack message and the Google Sheets upsert, and the error workflow firing (needs IT 00 published). 14 emails is a smoke test, not an accuracy benchmark: measure on a few hundred real emails in shadow mode before trusting the numbers.

## 6. Cost estimate

Measured in the final run: classification ≈ 1,100 input + 370 output tokens, draft ≈ 480 input + 530 output tokens (gpt-5-mini reasoning tokens count as output). At OpenAI's list price for gpt-5-mini ($0.25 per 1M input, $2.00 per 1M output tokens, check the current [pricing page](https://openai.com/api/pricing/)):

| Email type | Approx. cost |
|---|---|
| Newsletter / auto-reply (rules only) | $0 |
| Classified, no reply needed | ≈ $0.001 |
| Classified + reply draft | ≈ $0.002 |
| **1,000 emails / month** (mixed) | **≈ $1–2** |

## 7. Limitations and next steps

- **Threading of drafts.** The draft is created with the Gmail `threadId`. Gmail also expects `In-Reply-To` / `References` headers to thread a reply reliably, and n8n's draft operation does not expose them. Verify on a real inbox; if drafts appear outside the thread, switch to an HTTP Request node calling `users.drafts.create` with a raw MIME message.
- **At-least-once processing.** If the Gmail label step fails after the log row was written, the email is processed again on the next poll: the log row is updated (no duplicate), but a second draft or Slack alert can be created.
- **Drafts still need a human.** In the final run one draft said "will start investigating immediately", a small commitment the prompt tries to prevent. That is exactly why nothing is sent automatically.
- **Attachments are ignored.** An invoice sent as a PDF with an empty body goes to human review. Next step: extract PDF text for the classifier.
- **Next ideas:** a daily digest of `needs_review` emails, CRM hand-off for `sales_lead` (lead enrichment is project 05), per-sender history as extra context, and weekly accuracy stats from the sheet (category corrections made by humans).
