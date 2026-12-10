// Minimal stand-in for the OpenAI Responses API, used ONLY for local end-to-end tests.
// It returns deterministic, schema-valid JSON so the n8n logic around the model can be
// tested without an API key. The real model is tested separately in n8n cloud.
import http from 'node:http';
const PORT = Number(process.env.PORT || 8787);
const log = [];

function rubric() {
  return {
    criteria: [
      { id: 'n8n_workflows', name: 'n8n workflow building', description: 'Has built production n8n workflows.', weight: 5, must_have: true },
      { id: 'javascript', name: 'JavaScript', description: 'Writes JavaScript or TypeScript for data transformation.', weight: 4, must_have: true },
      { id: 'api_integrations', name: 'REST API integrations', description: 'Integrates REST APIs, webhooks and OAuth2.', weight: 4, must_have: false },
      { id: 'llm', name: 'LLM and AI agents', description: 'Has shipped features using LLMs or AI agents.', weight: 3, must_have: false },
      { id: 'sql', name: 'SQL databases', description: 'Uses PostgreSQL or similar.', weight: 2, must_have: false },
      { id: 'age', name: 'Young and dynamic', description: 'Under 30 years old.', weight: 2, must_have: false },
    ],
    min_years_experience: 2,
  };
}
const KEYWORDS = {
  n8n_workflows: ['n8n'], javascript: ['javascript', 'typescript', 'node.js'], api_integrations: ['rest api', 'webhook', 'oauth'],
  llm: ['llm', 'gpt', 'openai', 'ai agent', 'rag'], sql: ['postgres', 'sql', 'supabase'],
};
function screening(userText) {
  const cv = (userText.split('<cv>')[1] || '').split('</cv>')[0];
  const lines = cv.split('\n').map(l => l.trim()).filter(Boolean);
  const ids = [...userText.matchAll(/^- id: ([a-z0-9_]+) \|/gm)].map(m => m[1]);
  const criteria = ids.map(id => {
    const kws = KEYWORDS[id] || [id.replace(/_/g, ' ')];
    const hits = lines.filter(l => kws.some(k => l.toLowerCase().includes(k)));
    let score = hits.length >= 2 ? 3 : hits.length === 1 ? 2 : 0;
    let evidence = hits[0] ? hits[0].split(/\s+/).slice(0, 20).join(' ') : '';
    if (cv.includes('MOCK_FAKE_QUOTE') && id === 'llm') { score = 4; evidence = 'Led a team of 40 engineers building GPT-5 at OpenAI'; }
    return { id, score, evidence, reasoning: hits.length ? `${hits.length} relevant line(s)` : 'not mentioned' };
  });
  return {
    criteria, years_relevant_experience: 3,
    summary: 'Mock summary of the candidate for the recruiter.',
    strengths: ['Mock strength'], gaps: ['Mock gap'],
    interview_questions: ['Q1?', 'Q2?', 'Q3?'],
    suspected_prompt_injection: false,
  };
}
http.createServer((req, res) => {
  let body = '';
  req.on('data', c => (body += c));
  req.on('end', () => {
    let j = {};
    try { j = JSON.parse(body || '{}'); } catch (e) {}
    log.push({ url: req.url, format: j?.text?.format?.name });
    if (req.url.endsWith('/models')) { res.writeHead(200, { 'content-type': 'application/json' }); return res.end(JSON.stringify({ data: [{ id: 'gpt-5-mini', object: 'model' }] })); }
    if (process.env.FAIL === '1' || (typeof body === 'string' && body.includes('MOCK_FORCE_AI_ERROR'))) { res.writeHead(500, { 'content-type': 'application/json' }); return res.end(JSON.stringify({ error: { message: 'mock outage' } })); }
    const input = Array.isArray(j.input) ? j.input.map(m => typeof m.content === 'string' ? m.content : (m.content || []).map(c => c.text || '').join('')).join('\n') : String(j.input || '');
    const name = j?.text?.format?.name;
    const payload = name === 'scoring_rubric' ? rubric() : screening(input);
    const out = { id: 'resp_mock', object: 'response', created_at: Math.floor(Date.now() / 1000), status: 'completed', model: j.model || 'gpt-5-mini',
      output: [{ id: 'msg_mock', type: 'message', role: 'assistant', status: 'completed', content: [{ type: 'output_text', text: JSON.stringify(payload), annotations: [] }] }],
      usage: { input_tokens: 1000, output_tokens: 300, total_tokens: 1300 } };
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify(out));
  });
}).listen(PORT, () => console.log('mock openai on', PORT));
