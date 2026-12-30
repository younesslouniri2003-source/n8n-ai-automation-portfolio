# Multi-Agent Content Engine: trend research → writing → editing → illustration → approval (n8n)

A small **content team made of AI agents**, built as 3 n8n workflows. Every weekday morning it:

- **finds what is trending** in your niche from real, keyless feeds (Hacker News front page, Google News, DEV Community),
- **picks one topic** and proves it with signal ids (no invented trends),
- **researches it with tools** (Hacker News search + Wikipedia) and **drops any fact whose URL no tool returned**,
- **writes three formats**: a LinkedIn post, an X thread and a newsletter blurb,
- has a **second model (Claude) edit the draft** against the research brief, looping back to the writer up to 2 times,
- **designs an illustration** (keyless SVG title card by default, or Gemini Nano Banana / gpt-image-1),
- **queues everything for human approval** on a mobile review page with one-tap Approve / Reject.

Nothing is ever posted anywhere. Approved posts stay in the `ce_posts` table with status `approved`, ready for a publishing workflow (see project 02 for one).

---

## 1. The problem

Small teams want to post consistently about their field, but each post takes 1 to 2 hours: find something worth saying, check the facts, write it three times for three platforms, make an image. Single-prompt "AI writers" save time but **invent facts and statistics**, sound generic, and nobody checks them before they go out.

This engine splits the job the way a real content team does, with a **specialist for each step and a hard check between steps**, and keeps a human as the final gate.

## 2. Architecture

```
 Weekdays 08:00 (or Run Manually)
        │
 ┌──────▼──────────────────── CE 01 · Research, Write & Queue ────────────────────────────┐
 │ Engine Settings (niche, voice, banned phrases, min score, image provider)              │
 │ Get Recent Posts (ce_posts, to avoid repeats)                                          │
 │ Fetch HN front page ─ Fetch Google News RSS ─ Fetch DEV API   (each may fail safely)   │
 │ Build Signal List → S1..S60                                                            │
 │                                                                                        │
 │ ① Trend Scout (gpt-5-mini)  ──► Validate Pick: real signal ids? not a repeat?          │
 │ ② Researcher AI Agent (gpt-5-mini + tools: HN search, Wikipedia)                       │
 │                              ──► Check Brief Grounding: drop points citing unseen URLs │
 │ ┌──────────────── Writer ⇄ Editor loop (max 2 revisions) ───────────────┐              │
 │ │ ③ Writer (gpt-5-mini) → Lint Draft (code: lengths, banned phrases,    │              │
 │ │   numbers not in the brief) → ④ Editor (Claude Sonnet 5) →            │              │
 │ │   Revision Gate (code supervisor): ready / revise / needs_human_edit  │              │
 │ └───────────────────────────────────────────────────────────────────────┘              │
 │ ⑤ Art Director (gpt-5-mini) → Image Provider: demo SVG | Gemini | OpenAI               │
 │ Assemble Post (+ per-post review token) → Queue for Approval (ce_posts) → Run Summary  │
 └────────────────────────────────────────────────────────────────────────────────────────┘
        │ rows with status pending_approval / needs_human_edit
 ┌──────▼──────── CE 02 · Review & Approve (webhooks) ────────┐
 │ GET /content-review?key=…   → HTML queue with images,      │
 │                               3 formats, sources, editor   │
 │                               history, Approve / Reject    │
 │ GET /content-decision?key&post&token&action                │
 │   → 403 bad key/token · 404 unknown · 409 already decided  │
 │   → status approved / rejected + decided_at                │
 └────────────────────────────────────────────────────────────┘
 CE 00 · Error Logger ◄── error workflow of CE 01 and CE 02 → ce_errors table
```

### The agents

| Agent | Model / node | Input | Output (structured, validated) | Guardrail after it |
|---|---|---|---|---|
| **Trend Scout** | gpt-5-mini, Basic LLM Chain + Structured Output Parser | 60 numbered signals, niche, recent topics | topic, angle, why_now, relevance_score, signal_ids, research_queries | **Validate Pick** (code): at least one real signal id, topic not too close to a recent post |
| **Researcher** | gpt-5-mini, **AI Agent** with `Search Hacker News` and `Wikipedia` tools (max 8 iterations) | topic, angle, starting sources | summary, 4 to 6 key points each with `source_url`, caveats, audience takeaway | **Check Brief Grounding** (code): a point survives only if its URL appeared in a starting source or a tool result; fewer than 3 survivors fails the run |
| **Writer** | gpt-5-mini, Basic LLM Chain | brief, voice, editor feedback, previous draft | linkedin_post, x_thread[], newsletter_blurb, hashtags[] | **Lint Draft** (code): word and character limits, banned phrases, any number not found in the brief, exact metrics for the editor |
| **Editor** | **Claude Sonnet 5** (a different model on purpose), Basic LLM Chain | brief, draft, measured metrics, lint findings, its previous feedback | score 1-10 on an anchored rubric, accuracy_ok, unsupported_claims[], issues[] (max 4, required changes only), verdict | **Revision Gate** (code): ready only if verdict approve, score ≥ 8, no unsupported claims and clean lint |
| **Art Director** | gpt-5-mini, Basic LLM Chain | topic, final LinkedIn post, visual style | card_headline, image_prompt, alt_text | **Prepare Visual** (code): merges brand style, forbids text/logos/real people in the image |

All prompts and output schemas are in [`prompts/agent-prompts.md`](prompts/agent-prompts.md).

### Key design decisions

| Decision | Why |
|---|---|
| **The supervisor is code, not an LLM.** The Revision Gate, Validate Pick and Check Brief Grounding are deterministic Code nodes. | An "orchestrator agent" adds cost and another thing that can hallucinate. The routing rules (score threshold, max revisions, grounding) are simple, so they should be exact and testable. LLMs do the creative work; code does the judging of rules. |
| **The Editor runs on a different model (Claude) from the Writer (GPT).** | A model reviewing its own output tends to approve it. A second model catches different mistakes. In testing Claude flagged a "costly mistakes" claim the brief did not support and a hook that was only 2 words. |
| **Grounding is checked against the tool calls, not trusted.** The Researcher returns `intermediateSteps`, and Check Brief Grounding builds the set of URLs the tools really returned. | An LLM asked to "cite sources" will happily cite plausible URLs it never saw. Dropping uncited points is cheap and removes the main source of invented facts. |
| **Lint before the Editor, and the Editor gets exact metrics.** | LLMs count words badly. In the first test the Editor kept saying "under 120 words" about a 129-word post and scores stuck at 5-6. Passing measured numbers and an anchored rubric fixed it (see test log). |
| **Max 2 revisions, then a human.** Drafts that never pass are still queued, as `needs_human_edit` with the Editor's open issues. | Bounded cost and latency (each loop is two LLM calls). No work is lost, and the review page shows exactly what to fix. |
| **Image provider is a switch with a keyless `demo` mode.** | The n8n AI gateway used for testing does not support image generation, and not everyone has a Gemini/OpenAI image key. The demo renders a branded SVG title card in a Code node, so the whole pipeline runs with zero image keys. |
| **One `ce_posts` table is the queue, the audit log and the dedupe memory.** | The Scout reads recent topics from it to avoid repeats, the review page reads it, and every post keeps its sources, brief and editor history for later review. |
| **Per-post random review token + 409 on reuse.** | A forwarded or old link cannot flip a decision, and link-preview bots are ignored (`ignoreBots`). |

### Tech stack

n8n (Cloud, v2.x) · AI Agent node with tools (Hacker News, Wikipedia) · Basic LLM Chain + Structured Output Parser · OpenAI gpt-5-mini · Anthropic Claude Sonnet 5 · Google Gemini Nano Banana / OpenAI gpt-image-1 (optional) · RSS Read · HTTP Request · n8n Data Tables · Webhook + Respond to Webhook

## 3. Workflows (node-by-node summary)

### CE 01 · Research, Write & Queue (`workflows/01-research-write-queue.json`, 41 nodes)

| Stage | Nodes | Notes |
|---|---|---|
| Trigger + config | `Weekdays 08:00` (cron `0 8 * * 1-5`, Europe/Paris), `Run Manually`, `Engine Settings` (Set) | All knobs in one node: `brand_name`, `niche`, `audience`, `voice`, `language`, `news_query`, `devto_tag`, `banned_phrases`, `min_editor_score` (8), `max_revisions` (2), `image_provider` (`demo`/`gemini`/`openai`), `visual_style`, `review_page_url`. |
| Collect trend signals | `Get Recent Posts` (Data Table, last 30), `Fetch HN Front Page` (Hacker News node), `Fetch Google News` (RSS Read, `news.google.com/rss/search?q=<news_query> when:7d`), `Fetch DEV Community` (HTTP GET `dev.to/api/articles?tag=<tag>&top=7`), `Build Signal List` (Code) | Feeds run `executeOnce`, retry twice and `onError: continue`: one feed down does not stop the run. The run fails only if fewer than 5 signals arrive. |
| Trend Scout | `Trend Scout Agent` + `gpt-5-mini (Scout)` + `Scout Output`, `Validate Pick` (Code) | Validate Pick creates the `post_key` and keeps only the cited signals as starting sources. |
| Researcher | `Researcher Agent` (AI Agent v3.1, `returnIntermediateSteps`) + `gpt-5-mini (Researcher)` + `Search Hacker News` + `Wikipedia` + `Research Brief Output`, `Check Brief Grounding` (Code) | URL normalisation ignores `http/https`, trailing slashes, `utm_*` and Google News `oc=` parameters. |
| Writer ⇄ Editor loop | `Draft Request` (NoOp loop entry), `Writer Agent` + `gpt-5-mini (Writer)` + `Draft Output`, `Lint Draft`, `Editor Agent` + `Claude (Editor)` + `Review Output`, `Revision Gate`, `Needs Revision?` (IF, true → back to Draft Request) | Code nodes read upstream data with `$('Node').first()`, which returns the latest loop iteration. Claude uses `maxTokensToSample: 8000` and thinking disabled; the Editor node is `onError: continue` so a failed review counts as a "revise" round instead of killing the run. |
| Illustrate & queue | `Art Director Agent` + model + `Visual Output`, `Prepare Visual`, `Image Provider` (Switch), `Render Title Card (demo)` / `Generate Image (Nano Banana)` / `Generate Image (OpenAI)`, `Encode Image`, `Assemble Post`, `Queue for Approval` (Data Table insert), `Run Summary` | Images over 5 MB are rejected. The image is stored as base64 with its MIME type and alt text. |

### CE 02 · Review & Approve (`workflows/02-review-approve.json`, 16 nodes)

`GET Review Page` / `GET Decision Link` (Webhook, respond via node) → `Server Settings` (the review `key`) → `Valid Key?` (IF: key matches **and** is not the placeholder) → `Route Request` (Switch) → either `Get Review Queue` → `Build Review Page` → `Respond Review Page` (HTML), or `Find Post` → `Check Decision` → `Decision Valid?` → `Save Decision` → `Respond Decision Saved` / `Respond Decision Error` (status 400/403/404/409). Wrong key → `Respond 403`.

### CE 00 · Error Logger (`workflows/00-error-logger.json`)

`Error Trigger` → insert workflow name, execution id/URL, failed node and message into `ce_errors`. Set as the error workflow of CE 01 and CE 02.

## 4. Data tables

Create these two n8n Data Tables (the workflows reference them **by name**):

**`ce_posts`**: `post_key`, `status`, `topic`, `angle`, `why_now`, `sources_json`, `brief_json`, `linkedin_post`, `x_thread_json`, `newsletter_blurb`, `hashtags`, `image_provider`, `image_prompt`, `alt_text`, `image_mime`, `image_b64`, `editor_score` (number), `editor_attempts` (number), `editor_feedback`, `editor_history_json`, `review_token`, `decided_at` (date), `error`. All other columns are strings.

Status flow: `pending_approval` or `needs_human_edit` → `approved` / `rejected`.

**`ce_errors`**: `workflow_name`, `execution_id`, `execution_url`, `failed_node`, `message`, `mode` (all strings).

## 5. Setup

1. Create the two data tables above.
2. Import the three JSON files (**Workflows > Import from file**), CE 00 first.
3. Open CE 01 and CE 02 > **Settings > Error workflow** and pick "CE 00 · Error Logger" (the export uses a placeholder id).
4. Credentials:
   - **OpenAI** on the four `gpt-5-mini` model nodes (and `Generate Image (OpenAI)` if you use it).
   - **Anthropic** on `Claude (Editor)`. If you only have OpenAI, swap it for an OpenAI model node; keep it a different model from the Writer if you can.
   - **Google Gemini** on `Generate Image (Nano Banana)` only if `image_provider = gemini`.
   - The trend feeds and research tools need **no keys**.
5. In CE 01 > `Engine Settings`, set your niche, audience, voice, banned phrases and `review_page_url` (`https://<your-instance>/webhook/content-review?key=<your key>`).
6. In CE 02 > `Server Settings`, replace `CHANGE_ME_REVIEW_KEY` with a long random string. The placeholder is always rejected, so the page is closed until you do.
7. Run CE 01 with **Run Manually**, then open the review page. Publish CE 02 (to get the production webhook) and CE 01 (for the weekday schedule) only when you are happy with it.

## 6. Test log (9 Dec 2026, n8n Cloud, gateway credits)

All runs were manual executions in n8n Cloud. Workflows stay **unpublished**; nothing was posted.

| Run | What happened | Result |
|---|---|---|
| CE 01 #55 | Full run. Grounding dropped 3 of 6 research points whose Google News URLs had been rewritten by the Researcher. Editor round 1: 5/10, flagged an unsupported "latency" claim. Editor round 2 returned empty text (Claude hit the 2,000-token cap). | ❌ Found 2 bugs: URL normalisation and the Claude token cap. Fixed: `oc=` stripped in normalisation, `maxTokensToSample` 8000 + thinking off, Editor `onError: continue`. |
| CE 01 #61 | 60 signals (HN 30, Google News 15, DEV 15). Topic: "Containment and auditing for AI agents in small-business workflows". Researcher: 4 tool calls, 6 points, 0 dropped. Editor: 5 → 6 → 5, `accuracy_ok` true every round, lint clean. | ✅ Pipeline correct: queued as `needs_human_edit` after max revisions. ⚠️ Found a quality issue: the Editor re-counted words wrongly ("under 120 words" for 129) and listed items it called fine. |
| Fix | Lint Draft now passes exact metrics; Editor prompt gets the metrics, its previous feedback, an anchored 1-10 rubric, and may only list changes required to reach 8. | |
| CE 01 #65 | Topic: "Make AI agents recoverable: rollback and damage-limited workflows". 6 grounded points, 0 dropped. Editor round 1: **6/10** with 3 concrete issues (2-word hook, missing backups point, no caveat in the X thread). Writer revised. Round 2: **8/10, approve**, issues empty. Demo SVG card rendered. | ✅ Queued as `pending_approval` in 65 s. |
| CE 02 #62 | Review page with the placeholder key | ✅ 403 |
| CE 02 #66 | Review page with the real key | ✅ HTML with image, 3 formats, sources, editor history, Approve/Reject links |
| CE 02 #67 | Decision link with a wrong token | ✅ 403 "Invalid review link." |
| CE 02 #68 | Decision link with `action=publish_now` | ✅ 400 "Unknown action." |
| CE 02 #69 / #70 | Reject the run #61 post, then reuse the same link to approve | ✅ 200 `rejected`, then 409 "already reviewed (status: rejected)" |
| CE 02 #71 | Approve the run #65 post | ✅ 200, row status `approved` with `decided_at` |

Cost per run (approximate, list prices): about 6 to 10 LLM calls, roughly 25-40k input tokens in total. That is a few US cents per post with gpt-5-mini plus one or two Claude Sonnet reviews, plus the image if you use Gemini or OpenAI.

## 7. Verified vs. not verified

| Verified in n8n Cloud | Not verified |
|---|---|
| All three feeds, signal merge, Trend Scout + guard | **Gemini Nano Banana and gpt-image-1 image generation** (the AI gateway used for testing does not support image generation; nodes are configured but untested) |
| Researcher tool calls and grounding check (including a real drop of ungrounded points) | The weekday schedule trigger firing in production (workflow is unpublished) |
| Writer ⇄ Editor loop: revise path, approve path, needs_human_edit path | Behaviour with niches/languages other than the default English AI-automation niche |
| Demo SVG illustration, queue insert, run summary | The `Validate Pick` repeat guard firing on a real repeat (logic reviewed, not triggered) |
| Review page, approve, reject, 400/403/409 errors | The 404 path (unknown post) and the error logger firing from a production run |

## 8. Limitations and next steps

- **No publishing step on purpose.** Connect project 02's publisher, or a LinkedIn/X node, to rows with status `approved`.
- **Editing happens outside the page.** `needs_human_edit` posts must be edited in the data table before approving. A small edit form (n8n Form trigger) is the obvious next step.
- **Review tokens use `Math.random`.** Fine with the shared key in front of them; use `crypto.randomBytes` on self-hosted n8n where the module is allowed.
- **Google News links are redirect URLs.** The sources list shows the publisher title but links through Google News.
- **Trend signals are English-only** by default (`hl=en-US`); change `news_query`, the RSS parameters and `language` for other markets.
- **Images are stored as base64 in the table.** Fine for a review queue; move them to object storage (S3, Supabase Storage) at volume.
