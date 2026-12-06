#!/usr/bin/env node
// Zero-dependency OpenAI Chat Completions SSE mock server for AIShie single-tenant E2E tests.
// Exercises a deterministic 3-turn tool loop against Core via Runtime:
//   Turn 1: tool_call materials_search({"query":"quicksort pivot"})
//   Turn 2: tool_call document_read({"view":"get","document_id":"<id from tool output>"})
//   Turn 3: streamed assistant text chunks + usage -> [DONE]

import http from 'node:http';

let port = Number.parseInt(process.env.MOCK_MODEL_PORT || '19999', 10);
const host = process.env.MOCK_MODEL_HOST || '127.0.0.1';

const args = process.argv.slice(2);
for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '--port' && i + 1 < args.length) {
    port = Number.parseInt(args[i + 1], 10);
    i += 1;
  }
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function writeSseChunk(res, payload) {
  res.write(`data: ${JSON.stringify(payload)}\n\n`);
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      try {
        const raw = Buffer.concat(chunks).toString('utf8');
        resolve(raw ? JSON.parse(raw) : {});
      } catch (err) {
        reject(err);
      }
    });
    req.on('error', reject);
  });
}

function extractDocumentId(messages) {
  const toolTexts = messages
    .filter((m) => m && m.role === 'tool')
    .map((m) => (typeof m.content === 'string' ? m.content : JSON.stringify(m.content || '')));
  const combined = toolTexts.join('\n').replace(/\\"/g, '"');
  const match = combined.match(/"document_id"\s*:\s*"([^"]+)"/);
  return match ? match[1] : '';
}

function hasToolResult(messages) {
  return messages.some((m) => m && m.role === 'tool');
}

function hasCallRead(messages) {
  return messages.some((m) => {
    if (!m) return false;
    if (m.tool_call_id === 'call_read') return true;
    if (Array.isArray(m.tool_calls)) {
      return m.tool_calls.some((tc) => tc && tc.id === 'call_read');
    }
    return false;
  });
}

async function handleChatCompletions(req, res) {
  let body;
  try {
    body = await readJsonBody(req);
  } catch {
    res.writeHead(400, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'invalid json' } }));
    return;
  }

  const messages = Array.isArray(body.messages) ? body.messages : [];
  const model = typeof body.model === 'string' && body.model ? body.model : 'e2e-model';
  const stream = body.stream === true;
  const created = Math.floor(Date.now() / 1000);

  if (!stream) {
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({
      id: 'chatcmpl-probe',
      object: 'chat.completion',
      created,
      model,
      choices: [{
        index: 0,
        message: { role: 'assistant', content: 'OK' },
        finish_reason: 'stop',
      }],
      usage: { prompt_tokens: 6, completion_tokens: 1, total_tokens: 7 },
    }));
    return;
  }

  const firstTurn = !hasToolResult(messages);
  const secondTurn = !firstTurn && !hasCallRead(messages);
  const documentId = secondTurn ? extractDocumentId(messages) : '';
  if (secondTurn && !documentId) {
    res.writeHead(500, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'could not extract document_id from search tool result' } }));
    return;
  }

  res.writeHead(200, {
    'Content-Type': 'text/event-stream; charset=utf-8',
    'Cache-Control': 'no-cache',
    Connection: 'keep-alive',
  });

  if (firstTurn) {
    await sleep(600);
    writeSseChunk(res, {
      id: 'chatcmpl-e2e-1',
      object: 'chat.completion.chunk',
      created,
      model,
      choices: [{
        index: 0,
        delta: {
          role: 'assistant',
          tool_calls: [{
            index: 0,
            id: 'call_search',
            type: 'function',
            function: {
              name: 'materials_search',
              arguments: JSON.stringify({ query: 'quicksort pivot' }),
            },
          }],
        },
        finish_reason: null,
      }],
    });
    writeSseChunk(res, {
      id: 'chatcmpl-e2e-1',
      object: 'chat.completion.chunk',
      created,
      model,
      choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }],
      usage: { prompt_tokens: 40, completion_tokens: 18, total_tokens: 58 },
    });
    res.write('data: [DONE]\n\n');
    res.end();
    return;
  }

  if (secondTurn) {
    await sleep(500);
    writeSseChunk(res, {
      id: 'chatcmpl-e2e-2',
      object: 'chat.completion.chunk',
      created,
      model,
      choices: [{
        index: 0,
        delta: {
          role: 'assistant',
          tool_calls: [{
            index: 0,
            id: 'call_read',
            type: 'function',
            function: {
              name: 'document_read',
              arguments: JSON.stringify({ view: 'get', document_id: documentId }),
            },
          }],
        },
        finish_reason: null,
      }],
    });
    writeSseChunk(res, {
      id: 'chatcmpl-e2e-2',
      object: 'chat.completion.chunk',
      created,
      model,
      choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }],
      usage: { prompt_tokens: 60, completion_tokens: 15, total_tokens: 75 },
    });
    res.write('data: [DONE]\n\n');
    res.end();
    return;
  }

  await sleep(400);
  const pieces = ['Quicksort ', 'chooses ', 'a pivot.'];
  for (let i = 0; i < pieces.length; i += 1) {
    if (i > 0) await sleep(250);
    const delta = i === 0 ? { role: 'assistant', content: pieces[i] } : { content: pieces[i] };
    writeSseChunk(res, {
      id: 'chatcmpl-e2e-3',
      object: 'chat.completion.chunk',
      created,
      model,
      choices: [{ index: 0, delta, finish_reason: null }],
    });
  }
  await sleep(200);
  writeSseChunk(res, {
    id: 'chatcmpl-e2e-3',
    object: 'chat.completion.chunk',
    created,
    model,
    choices: [{ index: 0, delta: {}, finish_reason: 'stop' }],
    usage: { prompt_tokens: 80, completion_tokens: 12, total_tokens: 92 },
  });
  res.write('data: [DONE]\n\n');
  res.end();
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url || '/', `http://${req.headers.host || '127.0.0.1'}`);
  if (req.method === 'GET' && url.pathname === '/healthz') {
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('ok\n');
    return;
  }
  if (req.method === 'POST' && url.pathname === '/v1/chat/completions') {
    void handleChatCompletions(req, res);
    return;
  }
  res.writeHead(404, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ error: { message: `not found: ${req.method} ${url.pathname}` } }));
});

server.listen(port, host, () => {
  process.stdout.write(`mock-model listening on http://${host}:${port}\n`);
});

for (const sig of ['SIGTERM', 'SIGINT']) {
  process.on(sig, () => {
    server.close(() => process.exit(0));
  });
}
