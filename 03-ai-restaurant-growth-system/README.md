# AI Restaurant Growth System: QR rewards, AI menu host, ordering, referrals (n8n + PostgreSQL)

A complete **guest-growth loop for a restaurant**, built as 9 modular n8n workflows on top of a PostgreSQL rules engine:

- **QR opt-in at the table.** The guest chooses YES (rewards sign-up) or NO (just the menu). The sign-up is validated and deduplicated. It gives the guest a unique ID, a unique reward code, and a **complimentary appetizer valid for 24 days**.
- **AI menu host.** It answers questions about dishes, ingredients, allergens and recommendations **only from the verified menu database**. It escalates to staff when unsure, and it never says a dish is "safe".
- **Digital ordering.** Orders are linked to the table and the guest profile. Prices are computed server-side, a retry never creates a duplicate order, and staff work from a live board (accept, preparing, served) and close tables.
- **Lifecycle automations.** A post-visit review request (once per visit). A birthday treat 7 days before the birthday (once per year). A **single 7-day extension plus one reminder** for unredeemed welcome rewards. Configurable loyalty points and tiers.
- **Referral program.** A friend joins with your code. Once you have dined together, **you both get 15% off**. Self-referral and repeat use are blocked.
- **Owner dashboard.** Funnel, retention, revenue, rewards, referrals, reviews, AI topics and message delivery.

The restaurant, **Ember & Thyme**, is fictional and all data is demo data. Every workflow in n8n is **unpublished**, the email dispatcher is in **dry-run** mode, and nothing is ever sent to a real person.

![Guest flow: opt-in, confirmation, menu](docs/screenshots/guest-3-confirmation.png)

---

## 1. The problem

Restaurants get a lot of walk-in guests but know almost nothing about them. Paper loyalty cards get lost. Generic "AI chatbots" invent allergen answers. Marketing tools spam people or hand out the same reward twice. The owner wants three things:

- turn a QR scan into a **known, consenting customer** with a reason to come back,
- answer menu questions instantly **without risking an allergy incident**,
- run the follow-ups (review, birthday, reminder, referral) **automatically, exactly once, and only for people who agreed**,
- see what actually works.

## 2. Architecture

```
 Guest phone (QR: /?t=T04)        Staff tablet / Owner laptop
        │  HTTPS (JSON)                     │  header x-staff-token
        ▼                                   ▼
 ┌──────────────────────────── n8n ─────────────────────────────┐
 │ RG 01 QR & registration API   RG 03 Ordering & POS API        │
 │ RG 02 AI menu assistant ──► OpenAI gpt-5-mini (strict JSON)   │
 │ RG 04 Staff rewards API       RG 05 Reviews & preferences     │
 │ RG 08 Owner dashboard API                                     │
 │ RG 06 Daily lifecycle (00:10) RG 07 Notification dispatcher   │
 │                               (every 5 min, SMTP, dry run)    │
 │ RG 00 Error logger  ◄── every workflow's error workflow        │
 └──────────────┬───────────────────────────────────────────────┘
                │ only: select rg.<api_|job_ function>($1::jsonb)
                ▼
 ┌──────────── PostgreSQL (schema rg, Supabase-ready) ───────────┐
 │ 36 tables · RLS on · business rules in plpgsql functions      │
 │ UNIQUE constraints + row locks = no duplicate rewards/messages│
 │ notifications = outbox (dedupe_key UNIQUE)                    │
 └───────────────────────────────────────────────────────────────┘
```

### Key design decisions

| Decision | Why |
|---|---|
| **Business rules live in PostgreSQL functions.** n8n calls `rg.api_*` and `rg.job_*` only. | "No duplicate reward" and "only one extension" must hold even if two webhooks run at the same moment or a workflow is retried. Unique constraints, row locks and `FOR UPDATE SKIP LOCKED` guarantee that. Checking in an n8n IF node does not. The rules are also unit-testable (47 tests). |
| **Least privilege.** The n8n database role `rg_n8n` can only `EXECUTE` the API and job functions. It cannot read any table. | A leaked n8n credential cannot dump the customer table. This is tested. |
| **Outbox pattern for every message.** Each message is first a row with a unique `dedupe_key` (e.g. `birthday:<customer>:<date>`). RG 07 sends due rows. | A message can exist only once. Consent is **re-checked at send time**. Failures retry with backoff (5, 20, 45, 80 min). The reward code is scrubbed from the row after sending. |
| **The AI gets the whole verified menu in its instructions** (18 dishes, about 3.4k tokens), with no vector store. | A menu is small and must be exact. Retrieval could miss the one allergen line that matters. |
| **The OpenAI node with a strict JSON schema, plus a deterministic Code check.** | Dish cards (name, price, allergens) are rebuilt from the **database**, never from model text. Unknown dish ids are dropped. Allergy questions always end with "tell your server", unverified dishes force escalation, and "safe" wording triggers a caveat and a staff alert. |
| **Reward codes are stored as SHA-256 hashes.** Redemption needs the **code plus the last 4 digits of the phone**. | A code photographed or shared on social media is useless on its own. Brute force is throttled (10 failures in 10 minutes per staff token). |
| **The welcome reward is valid from the next visit**, for 24 local days (Europe/Paris). The extension is checked once a day with a 3-day grace period. | Matches "waiting for you on your next visit". If the scheduler is down for a few days, rewards are still extended correctly, and very old ones are not revived. |
| **A referral is rewarded only when both people dine together** (same table, same day). There is a monthly cap per referrer. | It blocks fake friends made with a second phone number. Self-referral from the same device or the same phone is rejected. |
| **The public review link is shown for every rating.** | Google's policy forbids "review gating", i.e. sending only happy guests to the public page. Low ratings also create a staff alert. |
| **POS is an adapter.** The *POS Settings* node in RG 03 has `pos_provider` (none or square) and `pos_dry_run`. | It works without any POS. A Square `CreateOrder` call is prepared but untested (see section 7). |

### Tech stack

n8n 2.x (Webhook, Postgres, Code, IF/Switch, OpenAI node v2.3 using the Responses API, Send Email/SMTP, Schedule, Error Trigger) · PostgreSQL 16 / Supabase · OpenAI gpt-5-mini · vanilla HTML/JS frontend (no build step) · Node test runner + Playwright for testing.

## 3. Customer journey (what the end-to-end test proves)

1. **Alice scans table T04 and taps YES.** The scan and her choice are logged for the funnel.
2. **She submits the form.** Invalid fields come back one by one, with nothing created. A valid form creates her profile, a code like `WLC-7KQ2-M9PX` valid until day 24, her consent record, and a queued confirmation email. The page shows: *"Congratulations! Your complimentary appetizer is waiting for you on your next visit. Your reward is valid for 24 days."*
3. **She submits again** with another phone format and an upper-case email. The system says she's already registered, gives no second reward, and reveals no data.
4. **She asks the AI host about allergens and orders** a shawarma with extra chicken plus a lemonade (€47.50, priced by the server). A double tap does not create a second order.
5. **Staff move the order** from accepted to preparing to served. An invalid status jump is refused. Redeeming the welcome code on the same visit is refused ("next visit").
6. **Staff close the table.** Alice gets +57 points (10 for the visit plus 1 per euro). A review request is scheduled 2 hours later, and she gets her referral code `ALICE-XXXX`.
7. **The dispatcher (dry run)** processes the due messages: confirmation, referral invite, review request, and the staff notifications. Her reward code is removed from the outbox. A second run processes nothing.
8. **She leaves a 5★ review once.** A second submit is refused.
9. **Day 25.** Her reward was not redeemed, so the daily job **extends it once by 7 days** and queues **one** reminder. A second run that day changes nothing.
10. **Day 26.** Bob scans table T08 with Alice's code and registers, so the referral is pending. A self-referral from Alice's phone is rejected.
11. **Alice joins Bob at T08.** Staff redeem her extended appetizer (wrong last-4 digits are refused, and a second use is refused).
12. **Bob orders and staff close T08.** The **referral completes**: both get 15% off and points (+50 for Alice, +25 for Bob), exactly once. Bob receives his own code, so the loop continues.
13. **Birthday.** 7 days before Bob's birthday he gets one message and one "Free birthday dessert", even after two job runs.
14. **The owner dashboard** shows the whole funnel (manager token only). Bob's unsubscribe link withdraws his consent and cancels queued marketing.

## 4. Workflows (node-by-node summary)

All workflows share one pattern: **Webhook (respond via node) → Set "Prepare" (build the JSON payload; staff token taken from a header) → Postgres `select rg.<fn>($1::jsonb)` → Respond to Webhook**. The HTTP status comes from the function's `http_status`. A database error goes to a "Respond 500" branch that returns a friendly message.

| Workflow | Trigger(s) | What it does |
|---|---|---|
| **RG 00 · Error Logger** | Error Trigger | Writes any workflow failure to `rg.automation_errors` and creates a staff alert. Set as the error workflow of all the others. |
| **RG 01 · QR Registration & Rewards API** | `POST /rg/scan`, `/rg/register`, `/rg/me` | Logs the scan and the YES/NO choice. Registration: validation, phone (E.164) and email normalisation, dedup, age check, per-table rate limit, unique ID, hashed reward code, consent record, referral check, confirmation message. `/me` returns points, tier, active rewards and the referral code. |
| **RG 02 · AI Menu Assistant** | `GET /rg/menu`, `POST /rg/chat` | Menu from the DB. Chat: *Load menu + history* (verified menu, last 8 messages, guest context, rate limit 30 per hour) → *Build prompt* → **OpenAI gpt-5-mini** with a strict JSON schema (`reply`, `dish_ids`, `topics`, `escalate_to_staff`, `escalation_reason`) → *Validate answer* (Code: allergy guard, unknown ids dropped, cards built from the DB, fallback answer if the model fails) → log and staff alert (max 3 per session per hour) → respond. Prompt: [prompts/menu-assistant-system-prompt.md](prompts/menu-assistant-system-prompt.md). |
| **RG 03 · Ordering & POS API** | `POST /rg/order`, `/rg/staff/board`, `/rg/staff/order-status`, `/rg/staff/close-table` | Server-side pricing with options, availability check, idempotency key, links to table, visit and profile, staff notification. The status machine allows only valid transitions. Closing a table completes visits, awards points, schedules the review, issues a referral code, and checks referrals. After an order, *Route to POS* (from the *POS Settings* node) either does nothing, logs the Square payload (dry run), or calls Square `CreateOrder` (live, untested). |
| **RG 04 · Staff Rewards & Loyalty API** | `POST /rg/staff/lookup`, `/rg/staff/redeem` | Member lookup by phone (shows code hints only). Redemption: code plus last-4 phone digits, validity window, single use (row lock plus UNIQUE), brute-force throttle, loyalty points. |
| **RG 05 · Reviews & Preferences API** | `POST /rg/review-context`, `/rg/review`, `/rg/unsubscribe` | Review once per visit, public link for every rating, low-rating staff alert. Unsubscribe withdraws consent and cancels queued marketing. |
| **RG 06 · Daily Lifecycle Jobs** | Schedule 00:10 Europe/Paris + manual | One call to `rg.job_daily_lifecycle()` (advisory lock, idempotent per local day): extensions plus reminders, expiries, birthday campaigns, referral expiry, closing stale visits, chat retention. A Set node gives a readable summary. |
| **RG 07 · Notification Dispatcher** | Every 5 min + manual | Claims up to 25 due messages (`SKIP LOCKED`; consent re-checked; skipped rows are logged with a reason) → one item per message → render the template (text plus escaped HTML) → **dry_run?** → mark as `dry_run`, or send by SMTP and mark `sent`/`failed` (retry with backoff). |
| **RG 08 · Owner Dashboard API** | `POST /rg/staff/dashboard` | Manager-only KPI JSON for a date range. |

**Settings, all in the database** (`rg.settings`, `rg.loyalty_rules`, `rg.loyalty_tiers`, `rg.message_templates`): welcome reward (24 days, title), extension (7 days, max 1, 3-day grace), birthday (7 days lead time, reward title), referral (15%, 30 days, monthly cap), review delay (120 min), points per event, tiers, all message texts, rate limits, AI limits. The owner changes behaviour without touching a workflow.

## 5. Setup

### 5.1 Database
1. Create a PostgreSQL 15+ database (Supabase works: SQL editor, or `psql` with the connection string).
2. Run in order: `database/01_schema.sql`, `02_functions.sql`, `03_analytics_and_roles.sql`, and `04_seed_demo.sql` (demo restaurant, change it for a real one).
3. Give the n8n role a password: `alter role rg_n8n with login password '<strong password>';`
4. **Before going live**, set `environment` to `production` in `rg.settings` (this disables the test clock) and replace the demo staff tokens (`rg.staff_users`, which stores SHA-256 hashes).

### 5.2 n8n
1. Import the 9 files in `workflows/`. They have stable ids, and RG 00 is already set as the error workflow of the others.
2. Create these credentials:

   | Credential | Used by | Notes |
   |---|---|---|
   | **Postgres** "Restaurant DB (rg_n8n)" | all | user `rg_n8n`, SSL on for Supabase |
   | **OpenAI** | RG 02 | n8n cloud can use its built-in AI credits |
   | **SMTP** | RG 07 | Brevo, Amazon SES, Postmark… only needed when `dry_run` is false |
   | **Bearer token** "Square access token" | RG 03 | only when *POS Settings* has `pos_provider = square` and `pos_dry_run = false` |
3. Publish the webhook workflows (01–05, 08) and the schedules (06, 07). Keep `dry_run = true` in RG 07 until the email provider, the sender domain (SPF/DKIM) and the templates are checked.

### 5.3 Frontend
`frontend/` is static HTML/JS with no build step. Set `API_BASE` in `frontend/config.js` to your n8n webhook URL, then host the folder on any static host (Netlify, Vercel, S3, or the restaurant's own site). Locally: `node frontend/serve.mjs`, then open `http://localhost:8080/?t=T04`.

- `index.html?t=T04` is the guest page (each table's QR code points to its own `?t=` URL; a friend's link adds `&ref=CODE`).
- `staff.html` is the staff board, `dashboard.html` the owner dashboard. `review.html?token=…` and `unsubscribe.html?token=…` are the email link targets.

| Staff board | Owner dashboard |
|---|---|
| ![Staff board](docs/screenshots/staff-board.png) | ![Owner dashboard](docs/screenshots/owner-dashboard.png) |

### 5.4 Run the tests
```bash
cd tests && npm install
npm run test:db    # 47 business-rule tests, needs local PostgreSQL (psql)
npm run test:e2e   # customer journey through a running n8n with the workflows imported and published
```

## 6. Test log (4 Dec 2026)

| What | How | Result |
|---|---|---|
| **Business rules** | `tests/db-business-rules.test.mjs`: 7 suites, 47 tests on PostgreSQL 16, run as the restricted `rg_n8n` role | **47/47 pass** ([log](tests/results/db-business-rules.log)). Covers validation, dedup, 10 parallel sign-ups giving 1 profile, ownership and timing of redemption, 6 parallel redemptions giving 1 success, brute force, the 24-day expiry, a single extension, consent at send time, idempotent jobs, birthdays incl. 29 Feb, ordering and pricing, the staff status machine, reviews, the referral cycle and fraud cases, outbox retry, unsubscribe, permissions, GDPR erasure. |
| **End-to-end journey through n8n** | `tests/e2e-customer-journey.test.mjs`: the exported workflow JSON imported into **n8n 2.50.7** (local), real webhooks over HTTP, RG 06 and RG 07 started via the n8n CLI, test clock moved to day 25, day 26 and the birthday | **20/20 pass** ([log](tests/results/e2e-customer-journey.log)), including **a full referral cycle**. Every response's HTTP status is checked against the body. |
| **AI menu host (live model)** | n8n cloud test runs of RG 02 with the **real menu context** from the DB and the model unpinned (gpt-5-mini) | 5 cases: sesame allergy plus an unverified dish, coeliac, popular dishes plus an unavailable dish, a dish that doesn't exist plus a budget for two, prompt injection. All facts and prices were correct and nothing was invented. Run 1 used the word "safe", which led to a prompt fix plus a deterministic guard. [Details](tests/results/ai-menu-assistant-cloud-test.md). |
| **AI outage** | Local n8n with an invalid OpenAI key | The guest gets a polite fallback and staff are alerted. |
| **Frontend** | Playwright (Chromium, iPhone 13 and desktop) against local n8n: opt-in, form validation, sign-up, menu, cart and order, chat, rewards, staff sign-in, status change, member lookup, close table, dashboard | Whole flow works with no console errors. Two display bugs found and fixed (order options shown as `[object Object]` on the staff board, and the dashboard list rendering). |

Bugs found by testing and fixed during the build: the HTTP status was overwritten by an order's `status` field (renamed to `http_status`); referral codes were not matched once dashes were stripped (canonical comparison plus index); **dish ingredients were never linked in the seed** (a data-modifying CTE isn't visible to its own statement; split into two statements and covered by a test); the Postgres query field must not use the `=` expression prefix.

**Cost of the AI host:** about 3.5k input and 0.7k output tokens per question with gpt-5-mini, so roughly **$0.002 per question** at OpenAI's list price ($0.25 / $2.00 per 1M tokens, [model page](https://developers.openai.com/api/docs/models/gpt-5-mini)). About 1,000 questions a month costs around $2.

## 7. What is verified vs. what still needs the real restaurant

| Area | Status |
|---|---|
| Database rules, idempotency, fraud checks, scheduling logic | ✅ Implemented and tested (47 tests) |
| n8n workflows (all 9) | ✅ Built in n8n cloud (unpublished). ✅ The exported JSON ran end-to-end on n8n 2.50.7 |
| AI menu host | ✅ Tested with the live model on the real menu (5 cases). ⚠️ Needs a larger evaluation and review by the restaurant before going live |
| Frontend | ✅ Tested in a browser against local n8n |
| Email sending | ⚠️ **Needs credentials.** Only dry run was tested. Needs an SMTP provider, a verified sender domain, and a real-inbox test |
| PostgreSQL hosting | ⚠️ **Needs credentials.** Tested on local PostgreSQL 16. The SQL is Supabase-compatible, but it has not been run on a Supabase project |
| POS (Square) | ⚠️ **Not tested.** The `CreateOrder` request is built per Square's docs, but it needs a Square sandbox account, a location id, and catalog mapping. The webhook signature check is not implemented |
| Real allergen data | ⚠️ **Manual approval.** The demo allergen sheet is fictional. The restaurant must enter and verify its own dishes (`allergen_info_verified`) |
| Legal | ⚠️ **Manual approval.** Privacy notice, consent text (version `v1`), data retention, and the GDPR erasure process (`rg.admin_anonymize_customer`) must be reviewed for the restaurant's country |
| SMS / WhatsApp | ❌ Not built. Email only; channels are a column, so adding SMS means adding a sender branch in RG 07 |

## 8. Limitations and next steps

- Staff authentication uses a per-person token. A real deployment should put the staff and owner pages behind proper login (e.g. Supabase Auth) and rotate tokens.
- `allowedOrigins` is `*` on the webhooks for the demo. Restrict it to the frontend's domain.
- Guests have no live order status (staff see it). It could poll a small `/rg/order-status` endpoint.
- The referral rule "dined together" fits a sit-down restaurant. A takeaway business would need a different proof, such as the friend's first paid order.
- Next: Square sandbox test, a 50-question AI evaluation in French and English, and an SMS channel.
