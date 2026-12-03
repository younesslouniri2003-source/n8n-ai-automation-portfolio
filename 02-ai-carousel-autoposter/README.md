# AI Carousel Autoposter: Instagram + TikTok (n8n + Gemini Nano Banana)

An automation that **plans, illustrates, quality-checks and publishes one 3-slide photo carousel per day** to Instagram and TikTok, with a human approval step in between.

- Gemini writes the concept, the slide headlines and the captions, avoiding themes it already used.
- **Nano Banana** (Gemini image model) renders each slide with its headline inside the image.
- A **GPT vision quality gate** scores every slide (spelling of the headline, artifacts, brand safety) and rejects weak carousels automatically.
- A small **review page** (served by n8n itself) shows the slides and captions with Approve / Reject buttons.
- Approved carousels go out once a day through the **Instagram Graph API** and the **TikTok Content Posting API**.

Built as four n8n workflows and three n8n data tables. No extra hosting: n8n serves the images to Instagram and TikTok itself.

> "3 pictures per day" is read as **one carousel with 3 slides per day**. `slide_count` (2 to 20) and both schedules are settings, so 3 separate posts per day is a config change, not a rebuild.

---

## 1. The problem

Small brands and creators know carousels perform well, but making one daily is a grind: an idea, a design per slide, two different captions, and uploading to two apps. Fully automated "AI posting bots" have the opposite problem: they publish misspelled, off-brand or unsafe images with nobody looking.

This system:

- produces a **ready-to-post carousel every morning** (concept, slides, captions, hashtags),
- **catches bad generations automatically** before a human ever sees them (garbled text, wrong scene, unsafe content),
- keeps a **human in control** with a one-tap approve/reject page on the phone,
- **publishes to both platforms** at a fixed time and records exactly what happened (IDs, statuses, errors),
- can **never post the same carousel twice**, and is **dry-run by default**.

## 2. Architecture

```
 ┌───────────── Workflow 1: Generate & Queue (daily 09:00) ─────────────────────────────┐
 Carousel Settings ─▶ Get recent themes ─▶ Gemini 2.5 Flash: plan concept (JSON)
                                                    │  validate + split into 1 item/slide
                                                    ▼
                         Image Provider switch:  gemini (Nano Banana) │ openai │ demo
                                                    ▼
                         Resize to 1080×1080 JPEG ─▶ base64 encode (8 MB guard)
                                                    ▼
                         GPT-5-mini vision QA per slide → {score, text_correct, safe, issues}
                                                    ▼
                         Save slides → data table carousel_images
                         Decide status: all safe AND text correct AND min score ≥ 7
                             ├─ pass → pending_approval   (or approved if approval is off)
                             └─ fail → rejected_qa  (with the reasons)
                         Queue post → data table carousel_posts
 └───────────────────────────────────────────────────────────────────────────────────────┘

 ┌───────────── Workflow 2: Media & Review Server (webhooks) ──────────────────────────────┐
 GET /carousel/media/<post>-<n>.jpg ─▶ lookup carousel_images ─▶ image/jpeg  (or 404)
                                      (also serves TikTok's URL-verification file)
 GET /carousel-review?key=…          ─▶ HTML page: pending carousels + Approve / Reject
 GET /carousel-decision?post&token&action ─▶ token check ─▶ approved / rejected  (or 409)
 └───────────────────────────────────────────────────────────────────────────────────────┘

 ┌───────────── Workflow 3: Publish (daily 18:00) ─────────────────────────────────────────┐
 Oldest approved post ─▶ build public image URLs ─▶ dry_run? ─▶ log only
                                                     └─▶ LOCK (status = publishing)
   Instagram: container per slide ─▶ CAROUSEL container ─▶ wait ─▶ status FINISHED? ─▶ media_publish
   TikTok:    creator_info (privacy check) ─▶ content/init PHOTO, PULL_FROM_URL ─▶ wait ─▶ status/fetch
   ─▶ Mark Published (IDs + status)   |   any API error ─▶ Mark Failed (reason)
   Parallel: delete slide images older than 14 days
 └───────────────────────────────────────────────────────────────────────────────────────┘

 Workflow 0: Error Logger. Error Trigger ─▶ data table carousel_errors (set as the error workflow of 1–3)
```

### Key design decisions

| Decision | Why |
|---|---|
| **Separate generate, approve and publish stages** connected by a status column | Each stage can fail or be re-run on its own. Generation can run ahead (a buffer of approved posts) and publishing stays a simple "take the oldest approved". |
| **Status machine** `pending_approval → approved → publishing → published / failed`, plus `rejected`, `rejected_qa` | One place shows what every carousel is doing. The publish step **locks** a post (`publishing`) before any API call, and failed posts are never retried automatically, so nothing is double-posted. |
| **Headline rendered inside the image + vision QA** | Image models still misspell text. The QA model compares the rendered headline with the expected one and the post is rejected if any slide is wrong, unsafe or under the score threshold. |
| **n8n serves the images itself** (base64 in a data table + webhook) | Instagram and TikTok both need a **public HTTPS URL** to pull images from. This avoids an extra S3 / Cloudinary account. Slides are cleaned up after 14 days. |
| **Pluggable image provider** (`gemini` / `openai` / `demo`) | Nano Banana is the default. The demo mode uses keyless placeholder photos so the whole pipeline can be tested without a paid image key. |
| **Per-post approval tokens + a review key** | The review page needs the secret key, and each Approve/Reject link carries a random 24-character token for that post. Re-using a link returns 409. |
| **Theme memory** | The last 20 themes are passed to the planner with "do not repeat", so the account doesn't post the same idea twice. |
| **Safe defaults** | `dry_run = true`, TikTok privacy `SELF_ONLY`, `is_aigc = true` (TikTok AI-generated content label), approval required. |
| **Error handling** | Retries with backoff on every model and API call, error outputs on every publish call routed to **Mark Failed** with a readable reason, and a shared Error Logger workflow. |

### Tech stack

n8n (Schedule, Webhook, Respond to Webhook, Switch, If, Code, Edit Image, Convert to File, Wait, HTTP Request, Data Tables, Error Trigger) · Google Gemini `gemini-2.5-flash` (planning) + `gemini-3.1-flash-image-preview` (Nano Banana, slides) · OpenAI `gpt-5-mini` (vision QA) · Instagram API with Instagram Login · TikTok Content Posting API.

## 3. Node-by-node summary

**Workflow 1: Generate & Queue** (`workflows/1-generate-and-queue.json`)

| Node | Type | What it does |
|---|---|---|
| Daily 09:00 / Run Manually | Schedule / Manual trigger | Starts a run. |
| Carousel Settings | Set | niche, audience, visual_style, slide_count (3), require_approval, min_qa_score (7), language, review_page_url, image_provider. |
| Get Recent Themes | Data table get | Last 20 posts, so the planner avoids repeats (always outputs, runs once). |
| Plan Carousel Concept | Google Gemini (text) | Returns strict JSON: theme, hook, visual_anchor, slides[headline, image_prompt, alt_text], captions, hashtags. Retries 3×. |
| Parse & Validate Concept | Code | Strips code fences, validates every field, builds `post_key`, review token, per-slide prompts (shared series look + headline), IG caption (≤ 2,200), TikTok title (≤ 90) and description. Throws a clear error if the model returned bad JSON. |
| Image Provider | Switch | Routes to Nano Banana, OpenAI `gpt-image-1` or the demo placeholder. |
| Generate Slide (Nano Banana) | Google Gemini (image) | One image per slide into binary `data`. Retries 3×. |
| Resize to 1080 JPEG | Edit Image | 1080×1080 JPEG, quality 88 (Instagram only accepts JPEG). |
| Encode Slide | Code | Reads the binary, enforces an 8 MB limit, adds base64. |
| QA Check Slide | OpenAI (image analyze) | Scores each slide 1–10 and checks headline spelling and safety, as JSON. |
| Score Slides | Code | Parses the QA JSON defensively (unparseable = score 0, fails closed). |
| Save Slide Images | Data table insert | Stores the slide in `carousel_images`. |
| Decide Post Status | Code | Average/min score, safety and text checks, then the status and the rejection reasons. |
| Queue Carousel Post / Run Summary | Data table insert / Set | Stores the post and returns the next step (review link or rejection reason). |

**Workflow 2: Media & Review Server** (`workflows/2-media-and-review-server.json`): three GET webhooks share one **Server Settings** node and a **Route Request** switch (media / review / decision). The review page is HTML built in a Code node with all values escaped.

**Workflow 3: Publish** (`workflows/3-publish-instagram-tiktok.json`): see the diagram. Instagram calls use an *HTTP Query Auth* credential (`access_token`), TikTok calls use an *HTTP Bearer Auth* credential.

**Workflow 0: Error Logger** (`workflows/0-error-logger.json`): Error Trigger → `carousel_errors`.

### Data tables

| Table | Columns |
|---|---|
| `carousel_posts` | post_key, status, theme, hook, ig_caption, tiktok_title, tiktok_description, slide_count (number), qa_avg_score (number), review_token, ig_media_id, tiktok_publish_id, tiktok_status, error, approved_at (date), published_at (date) |
| `carousel_images` | post_key, slide (number), image_key, mime_type, data_b64, prompt, qa_score (number), qa_notes |
| `carousel_errors` | workflow_name, execution_id, execution_url, failed_node, message, mode |

## 4. Setup

### 4.1 Import

1. Create the three data tables above (all other columns are strings).
2. Import the four JSON files (Workflows > Import from file). Data-table nodes find the tables by name.
3. Publish **workflow 0** and set it as the *Error workflow* of workflows 1–3 (Workflow settings).
4. In **workflow 2 > Server Settings**, replace `CHANGE_ME_REVIEW_KEY` with a long random string and `YOUR_INSTANCE` with your n8n host. Publish workflow 2. Copy the production URL of **GET Media File** (it contains a webhook ID) into `media_base_url` in workflow 2 and workflow 3 (without `/:file`).
5. In **workflow 1 > Carousel Settings**, set your niche, audience, visual style and `review_page_url` (`https://<host>/webhook/carousel-review?key=<your key>`).

### 4.2 Credentials

| Service | What you need | Used by |
|---|---|---|
| **Google Gemini (Nano Banana)** | A Gemini API key from Google AI Studio, with billing enabled (image generation is a paid model). n8n credential: *Google Gemini (PaLM) API*. | Plan Carousel Concept, Generate Slide (Nano Banana) |
| **OpenAI** | API key (n8n Cloud's free AI credits also cover the QA step). | QA Check Slide, optional OpenAI image fallback |
| **Instagram** | A **Business or Creator** Instagram account, a Meta developer app using *Instagram API with Instagram Login*, permissions `instagram_business_basic` + `instagram_business_content_publish`, a long-lived access token and your Instagram user ID. n8n credential: *Query Auth*, name `access_token`. Put the user ID in `ig_user_id`. | IG nodes in workflow 3 |
| **TikTok** | A TikTok developer app with the **Content Posting API** and the `video.publish` scope, plus your **URL prefix verified** in the app (photo posts can only be pulled from a verified domain or URL prefix). n8n credential: *Bearer Auth* with a user access token. | TikTok nodes in workflow 3 |

**Platform rules worth knowing**

- **TikTok audit:** until TikTok audits your app, every post is forced to **private (SELF_ONLY)**. That's why the default privacy level is `SELF_ONLY`. After the audit, change `tiktok_privacy_level`. The workflow checks the allowed levels with `creator_info` before posting.
- **TikTok tokens expire after 24 hours.** For unattended posting, add a small token-refresh step (TikTok uses `client_key`, not the standard OAuth2 `client_id`, so n8n's generic OAuth2 credential doesn't refresh it). This is the main open item.
- **TikTok URL verification:** set `tiktok_verification_file` / `tiktok_verification_content` in workflow 2 to serve TikTok's verification file under the media URL prefix. (Built but **not yet verified with TikTok**.)
- **Instagram:** JPEG only, up to 20 items per carousel, and an account limit on API-published posts per 24 hours (Meta's docs give 50 in one place and 100 in another; one post a day is far below either).

### 4.3 Go live

1. Run workflow 1 manually and open the review page.
2. Approve a carousel, then run workflow 3 manually with `dry_run = true` and check `carousel_posts.error` shows "Dry run … would post 3 slides…".
3. Set `dry_run = false`, run once more by hand, check both apps, then publish workflows 1 and 3 so the schedules run.

## 5. Test log (first build, 3 Dec 2026)

All runs on n8n Cloud. "Pinned" means the external API reply was simulated with n8n pin data; everything else ran for real.

| # | Test | Result |
|---|---|---|
| 1 | Concept planning with Gemini 2.5 Flash, JSON validation, 3 slide items, captions | ✅ Passed in every run |
| 2 | Nano Banana through n8n's free AI credits | ❌ Not supported by the credits ("Gateway credits don't currently support this operation"), same for `gpt-image-1`. **Needs your own Gemini key.** This is why the provider switch and demo mode exist. |
| 3 | Full workflow 1 in **demo** mode (placeholder photos) | ✅ Ran end to end in 53 s. 3 slides resized to 1080×1080 JPEG and stored (≈ 200–500 KB each), post queued. |
| 4 | **QA gate** on those placeholder photos | ✅ Correctly **rejected** the carousel (score 1/10): "headline missing", "photographic seascape, not a 3D illustration", and it even spotted unrelated text on a poster in one photo. |
| 5 | Media webhook serving a stored slide | ✅ Returned a 196 kB `image/jpeg` |
| 6 | Review page with the right key / wrong key | ✅ HTML page with slides, captions and buttons / ✅ 403 |
| 7 | Approve link, then the same link again | ✅ Status `approved` / ✅ 409 "already reviewed" |
| 8 | Publish in dry run | ✅ Picked the approved post, built 3 public URLs, logged "would post 3 slides to Instagram TikTok", sent nothing |
| 9 | Publish happy path (Instagram + TikTok replies pinned) | ✅ Lock → 3 IG slide containers → carousel → FINISHED → publish → TikTok creator_info → init → PUBLISH_COMPLETE → `published` with both IDs |
| 10 | Publish failure path (TikTok `FAILED`, `url_ownership_unverified`, pinned) | ✅ `failed` with "TikTok fail_reason: url_ownership_unverified" |
| 11 | Old-image cleanup | ✅ Ran (nothing older than 14 days yet) |

**Not tested yet (needs your accounts):** real Nano Banana output quality and pass rate through the QA gate, real Instagram and TikTok API calls, TikTok URL-prefix verification served by n8n, and the error workflow firing (needs workflow 0 published).

## 6. Cost estimate (per carousel, to be confirmed on real runs)

| Step | Approx. cost |
|---|---|
| Concept (Gemini 2.5 Flash, ~1.5k tokens) | < $0.01 |
| 3 slides with Nano Banana | ≈ $0.12–0.20 (check current Gemini image pricing) |
| 3 QA checks (gpt-5-mini vision, low detail) | < $0.01 |
| **Total** | **≈ $0.15–0.20 per day** |

## 7. Limitations and next steps

- **TikTok token refresh** isn't automated yet (tokens last 24 h). Next step: a small daily refresh workflow storing the token in a data table.
- Images live in an n8n data table as base64. That's fine at this volume (3 slides/day, auto-cleaned), but at scale use object storage (S3 / R2 / Cloudinary). Only the media route changes.
- Instagram container status is checked once after 20 s. Large carousels may need a polling loop.
- If one platform succeeds and the other fails, the post is marked `failed` with the Instagram media ID kept, so you can see it was half-published. It's never retried automatically, by design.
- Next ideas: regenerate only the failed slides instead of the whole post, A/B test hooks, pull performance metrics back from both APIs to steer future themes.
