# Agent prompts and output schemas

Copied from the CE 01 workflow so they can be reviewed without opening n8n. `{{ … }}` blocks are n8n expressions; `$("Engine Settings")` is the config node.

## Trend Scout (gpt-5-mini, Basic LLM Chain)

Prompt:

```text
Pick today's topic for our content.

NICHE: {{ $("Engine Settings").first().json.niche }}
AUDIENCE: {{ $("Engine Settings").first().json.audience }}

TREND SIGNALS (collected in the last few days):
{{ $json.signals_text }}

TOPICS WE ALREADY COVERED (do not repeat or closely paraphrase):
{{ $json.recent_topics.length ? $json.recent_topics.join(" | ") : "none yet" }}

Rules:
- Choose ONE topic that clearly fits the niche and that this audience can act on. Skip signals that are off-niche, pure politics, funding gossip or celebrity news.
- Prefer topics backed by several signals or by high engagement.
- signal_ids: 1 to 4 ids from the list above (like "S3") that support the topic. Only ids that exist in the list.
- angle: a practical, specific angle (a lesson, a how-to, a myth to bust), not a news recap.
- research_queries: 2-3 short keyword searches the researcher should run.
```

Output schema:

```json
{
  "type": "object",
  "required": [
    "topic",
    "angle",
    "why_now",
    "signal_ids",
    "research_queries",
    "relevance_score"
  ],
  "properties": {
    "topic": {
      "type": "string",
      "description": "Short topic title, max 12 words"
    },
    "angle": {
      "type": "string",
      "description": "The specific, useful angle for our audience"
    },
    "why_now": {
      "type": "string",
      "description": "Why this is timely, referring to the signals"
    },
    "signal_ids": {
      "type": "array",
      "items": {
        "type": "string"
      },
      "description": "1-4 ids like S3 from the list that back this topic"
    },
    "research_queries": {
      "type": "array",
      "items": {
        "type": "string"
      },
      "description": "2-3 short search queries for the researcher"
    },
    "relevance_score": {
      "type": "number",
      "description": "1-10 fit with the niche"
    }
  }
}
```

## Researcher (gpt-5-mini, AI Agent with Hacker News + Wikipedia tools)

System message:

```text
You are the Researcher in a small content team. You turn a chosen topic into a short, verified research brief.

Tools:
- "Search Hacker News": keyword search of Hacker News stories (titles, URLs, points, objectID).
- "Wikipedia": background facts and definitions.

Rules:
- Make at most 4 tool calls in total, then answer.
- Every key point must have a source_url that appeared in the STARTING SOURCES or in a tool result. For Hacker News results use the story url, or https://news.ycombinator.com/item?id=<objectID>. For Wikipedia use https://en.wikipedia.org/wiki/<Page_Title> of a page the tool returned.
- Never invent statistics, quotes, dates or names. If a number is not in a source, leave it out.
- 4 to 7 key points, each one sentence, concrete and useful for the audience.
- caveats: what is uncertain, disputed or hype.
- audience_takeaway: one sentence the reader can act on.
```

Prompt:

```text
TOPIC: {{ $json.topic }}
ANGLE: {{ $json.angle }}
WHY NOW: {{ $json.why_now }}
AUDIENCE: {{ $("Engine Settings").first().json.audience }}

STARTING SOURCES:
{{ $json.sources.map(s => "- " + s.title + " (" + s.source + ") " + s.url + (s.discussion_url ? " | discussion: " + s.discussion_url : "")).join("\n") }}

SUGGESTED SEARCHES: {{ $json.research_queries.join("; ") }}

Research the topic with your tools and return the brief.
```

Output schema:

```json
{
  "type": "object",
  "required": [
    "summary",
    "key_points",
    "caveats",
    "audience_takeaway"
  ],
  "properties": {
    "summary": {
      "type": "string"
    },
    "key_points": {
      "type": "array",
      "items": {
        "type": "object",
        "required": [
          "point",
          "source_url"
        ],
        "properties": {
          "point": {
            "type": "string"
          },
          "source_url": {
            "type": "string"
          }
        }
      }
    },
    "caveats": {
      "type": "array",
      "items": {
        "type": "string"
      }
    },
    "audience_takeaway": {
      "type": "string"
    }
  }
}
```

## Writer (gpt-5-mini, Basic LLM Chain)

Prompt:

```text
Write one piece of content in three formats from the research brief below.

BRAND: {{ $("Engine Settings").first().json.brand_name }}
NICHE: {{ $("Engine Settings").first().json.niche }}
AUDIENCE: {{ $("Engine Settings").first().json.audience }}
VOICE: {{ $("Engine Settings").first().json.voice }}
LANGUAGE: {{ $("Engine Settings").first().json.language }}

TOPIC: {{ $json.topic }}
ANGLE: {{ $json.angle }}
WHY NOW: {{ $json.why_now }}

RESEARCH BRIEF (the ONLY facts you may use):
{{ JSON.stringify($json.brief, null, 2) }}

RULES
- Use only facts from the brief. No invented numbers, percentages, quotes, names or dates. If you are not sure a number is in the brief, do not use it.
- linkedin_post: 120 to 220 words. The first line is a hook under 15 words. Short paragraphs. One concrete takeaway. End with a question to the reader. No hashtags and no links in the body.
- x_thread: 3 to 6 tweets, each under 270 characters. Tweet 1 works on its own. No hashtags.
- newsletter_blurb: 50 to 90 words, plain and useful, ending with the most relevant source URL from the brief.
- hashtags: 3 to 5, without the # sign.
- Never use these phrases: {{ $("Engine Settings").first().json.banned_phrases }}
{{ $json.attempt > 0 ? "\nREVISION ROUND " + $json.attempt + ". The editor rejected the previous draft. Fix EVERY issue below and keep what already worked.\nEDITOR FEEDBACK:\n" + $json.feedback + "\n\nPREVIOUS DRAFT:\n" + JSON.stringify($json.previous_draft, null, 2) : "" }}
```

Output schema:

```json
{
  "type": "object",
  "required": [
    "linkedin_post",
    "x_thread",
    "newsletter_blurb",
    "hashtags"
  ],
  "properties": {
    "linkedin_post": {
      "type": "string"
    },
    "x_thread": {
      "type": "array",
      "items": {
        "type": "string"
      }
    },
    "newsletter_blurb": {
      "type": "string"
    },
    "hashtags": {
      "type": "array",
      "items": {
        "type": "string"
      }
    }
  }
}
```

## Editor (Claude Sonnet 5, Basic LLM Chain)

Prompt:

```text
Review this draft against the research brief and the rules. You did not write it.

AUDIENCE: {{ $("Engine Settings").first().json.audience }}
VOICE: {{ $("Engine Settings").first().json.voice }}

RESEARCH BRIEF (the only allowed facts):
{{ JSON.stringify($json.brief, null, 2) }}

DRAFT (round {{ $json.attempt + 1 }}):
{{ JSON.stringify($json.draft, null, 2) }}

MEASURED BY CODE (exact, do not recount or comment on lengths):
{{ JSON.stringify($json.metrics) }}

AUTOMATED LINT FINDINGS (each one must be fixed):
{{ $json.lint.length ? $json.lint.map(l => "- " + l).join("\n") : "none" }}

YOUR FEEDBACK FROM THE PREVIOUS ROUND (check whether it was applied):
{{ $json.feedback || "none, this is the first round" }}

PLATFORM RULES: LinkedIn hook under 15 words, ends with a question, no hashtags in the body (the hashtags field is appended when publishing). X thread 3-6 tweets, adapted for X rather than copied from LinkedIn. Newsletter blurb ends with a source URL. Lengths are enforced by the lint step above.

SCORING RUBRIC (overall score 1-10):
- 9-10: accurate, strong specific hook, clear and useful, ready to publish as is.
- 8: accurate and publishable; only optional polish left.
- 6-7: accurate but one real weakness (weak hook, vague advice, off-voice) that a reader would notice.
- 4-5: an unsupported claim, a missing core idea from the brief, or several real weaknesses.
- 1-3: inaccurate or off-topic.
Do not lower the score for optional preferences. If every item from your previous feedback was fixed and nothing new is wrong, score 8 or higher.

Return:
- unsupported_claims: every statement, number or name that is NOT supported by the brief. Empty array if none.
- accuracy_ok: true only if unsupported_claims is empty.
- issues: only changes that are REQUIRED to reach 8, at most 4, each one instruction for the writer. Never list something that is already fine, and never list optional ideas. Empty array if none.
- verdict: "approve" if the score is {{ $("Engine Settings").first().json.min_editor_score }} or higher, accuracy_ok is true and there are no lint findings. Otherwise "revise".
- strengths: one sentence on what works.
```

Output schema:

```json
{
  "type": "object",
  "required": [
    "score",
    "accuracy_ok",
    "unsupported_claims",
    "issues",
    "verdict",
    "strengths"
  ],
  "properties": {
    "score": {
      "type": "number",
      "description": "1-10 overall"
    },
    "accuracy_ok": {
      "type": "boolean"
    },
    "unsupported_claims": {
      "type": "array",
      "items": {
        "type": "string"
      }
    },
    "issues": {
      "type": "array",
      "items": {
        "type": "string"
      }
    },
    "verdict": {
      "type": "string",
      "enum": [
        "approve",
        "revise"
      ]
    },
    "strengths": {
      "type": "string"
    }
  }
}
```

## Art Director (gpt-5-mini, Basic LLM Chain)

Prompt:

```text
Design the illustration for this post.

VISUAL STYLE: {{ $("Engine Settings").first().json.visual_style }}
TOPIC: {{ $json.topic }}
LINKEDIN POST:
{{ $json.draft.linkedin_post }}

Return:
- card_headline: max 8 words, punchy, for a title card (no hashtags, no emojis).
- image_prompt: one simple metaphorical scene (subject, composition, colours) that fits the style. No text, letters, logos, screenshots or real people.
- alt_text: one sentence describing the image for screen readers.
```

Output schema:

```json
{
  "type": "object",
  "required": [
    "card_headline",
    "image_prompt",
    "alt_text"
  ],
  "properties": {
    "card_headline": {
      "type": "string",
      "description": "Max 8 words, for the title card"
    },
    "image_prompt": {
      "type": "string",
      "description": "Scene description only, no text in the image"
    },
    "alt_text": {
      "type": "string"
    }
  }
}
```
