# n8n AI Automation Portfolio

Production-style AI automations built with **n8n**, LLMs and real business logic: grounded answers, tool-using agents, human-in-the-loop handoff, error handling and tests.

| # | Project | What it does | Status |
|---|---|---|---|
| 01 | [RAG Customer Support Chatbot](01-rag-support-chatbot/) | Answers customer questions only from company docs, cites sources, remembers the conversation and escalates to a human with a ready-made ticket. | ✅ Built and tested |
| 02 | [AI Carousel Autoposter](02-ai-carousel-autoposter/) | Plans a daily 3-slide carousel, renders it with Gemini Nano Banana, quality-checks every slide with GPT vision, waits for one-tap approval and publishes to Instagram and TikTok. | ✅ Built, tested in dry run |
| 03 | [AI Restaurant Growth System](03-ai-restaurant-growth-system/) | QR opt-in rewards, an AI menu host grounded in a verified allergen database, table ordering, birthday/reminder/review automations and a referral loop, on 9 n8n workflows plus a PostgreSQL rules engine. | ✅ Built, tested end to end (dry run) |
| 04 | [AI Inbox Triage Agent](04-ai-inbox-triage-agent/) | Classifies every new Gmail message with gpt-5-mini plus hard business rules, drafts replies (never sends), alerts Slack on urgent mail and logs every decision to Google Sheets. | ✅ Built, tested in dry run |
| 05 | [Lead Enrichment & Outreach](05-lead-enrichment-outreach/) | Researches each inbound lead from its website (Firecrawl), scores it against an ICP with GPT-5-mini, and drafts a personalized email built only on quotes verified on the site. A human approves every send (dry run by default). | ✅ Built, tested in dry run |
| 06 | [CV Screening Pipeline](06-cv-screening-pipeline/) | Turns a job description into a fair rubric, screens PDF or API applications blind with quote-verified AI scores, keeps a recruiter in charge of every rejection and lets shortlisted candidates book their own interview slot, on 8 n8n workflows. | ✅ Built, tested end to end (dry run) |
| 07 | [Multi-Agent Content Engine](07-multi-agent-content-engine/) | Five agents (trend scout, tool-using researcher, writer, Claude editor, art director) turn live trends into a fact-checked LinkedIn post, X thread and newsletter blurb with an image, queued for one-tap approval. | ✅ Built, tested (dry run) |

## How each project is documented

Every folder contains:

- `README.md`: the business problem, architecture, design decisions, setup, demo script, test log and limitations
- `workflows/*.json`: n8n workflows you can import directly (no credentials included)

## Stack

n8n · PostgreSQL / Supabase · OpenAI (gpt-5-mini, text-embedding-3-small) · Google Gemini (2.5 Flash, Nano Banana) · Instagram Graph API · TikTok Content Posting API · AI Agent + tools · vector stores · n8n Data Tables · Form & Chat triggers

## Running a workflow

1. In n8n, go to **Workflows > Import from file** and pick a JSON file.
2. Add your own credentials (for example OpenAI) to the nodes that need them.
3. Follow the setup steps in that project's README.
