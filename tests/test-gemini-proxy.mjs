#!/usr/bin/env node
// Integration tests for the zero-dependency Gemini <-> OpenAI proxy embedded
// in examples/profiles/geminiproxy.sh. Extracts the exact proxy source from
// the drop-in profile, launches it against a local mock OpenAI-compatible
// server, and verifies auth, routing, streaming, tool calling, thinking,
// schema normalization, JSON mode, countTokens, and error propagation.

import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const PROFILE = path.join(REPO, 'examples', 'profiles', 'geminiproxy.sh');

let passed = 0;
let failed = 0;

async function test(name, fn) {
  try {
    await fn();
    passed++;
    console.log(`  ok - ${name}`);
  } catch (err) {
    failed++;
    console.error(`  FAIL - ${name}`);
    console.error(`    ${err?.stack || err}`);
  }
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const s = http.createServer();
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
    s.on('error', reject);
  });
}

// Extract the exact JS embedded in examples/profiles/geminiproxy.sh
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ai-sandbox-geminiproxy-'));
const proxyPath = path.join(tmpDir, 'gemini-openai-proxy.mjs');
const proxySource = execFileSync(
  'bash',
  ['-c', 'source "$1" && profile_geminiproxy_proxy_source', 'bash', PROFILE],
  { encoding: 'utf8' },
);
fs.writeFileSync(proxyPath, proxySource, { mode: 0o755 });

let lastUpstreamReq = null;
let upstreamHandler = null;

const upstreamServer = http.createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    const raw = Buffer.concat(chunks).toString('utf8');
    lastUpstreamReq = {
      method: req.method,
      url: req.url,
      headers: req.headers,
      body: raw ? JSON.parse(raw) : null,
    };
    if (!upstreamHandler) {
      res.writeHead(500, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'no handler configured' } }));
      return;
    }
    upstreamHandler(lastUpstreamReq, res);
  });
});

const upstreamPort = await getFreePort();
const proxyPort = await getFreePort();
await new Promise((r) => upstreamServer.listen(upstreamPort, '127.0.0.1', r));

const PROXY_TOKEN = 'ai-sandbox-test-local-token-1234567890';
const UPSTREAM_KEY = 'sk-upstream-secret-test-key';

const proxyProc = spawn(process.execPath, [proxyPath], {
  env: {
    ...process.env,
    PROXY_HOST: '127.0.0.1',
    PROXY_PORT: String(proxyPort),
    PROXY_TOKEN,
    UPSTREAM_BASE_URL: `http://127.0.0.1:${upstreamPort}/v1`,
    UPSTREAM_API_KEY: UPSTREAM_KEY,
    UPSTREAM_MODEL: 'deepseek-v4-pro',
    UPSTREAM_SMALL_MODEL: 'deepseek-flash',
    UPSTREAM_TIMEOUT_MS: '10000',
    UPSTREAM_STREAM_USAGE: 'on',
  },
  stdio: ['ignore', 'pipe', 'pipe'],
});

let proxyStderr = '';
proxyProc.stderr.on('data', (d) => { proxyStderr += d.toString('utf8'); });

const baseUrl = `http://127.0.0.1:${proxyPort}`;

// Wait for proxy /healthz
for (let i = 0; i < 40; i++) {
  try {
    const r = await fetch(`${baseUrl}/healthz`);
    if (r.ok) break;
  } catch {}
  await new Promise((r) => setTimeout(r, 50));
}

try {
  console.log('== gemini-openai-proxy integration tests');

  await test('/healthz responds 200 without auth', async () => {
    const r = await fetch(`${baseUrl}/healthz`);
    assert.equal(r.status, 200);
    const j = await r.json();
    assert.equal(j.ok, true);
    assert.equal(j.model, 'deepseek-v4-pro');
    assert.equal(j.smallModel, 'deepseek-flash');
  });

  await test('auth rejects missing or wrong token and accepts x-goog-api-key, ?key=, and Bearer', async () => {
    const r1 = await fetch(`${baseUrl}/v1beta/models`);
    assert.equal(r1.status, 401);
    const e1 = await r1.json();
    assert.equal(e1.error.status, 'UNAUTHENTICATED');

    const r2 = await fetch(`${baseUrl}/v1beta/models`, { headers: { 'x-goog-api-key': 'wrong' } });
    assert.equal(r2.status, 401);

    const r3 = await fetch(`${baseUrl}/v1beta/models`, { headers: { 'x-goog-api-key': PROXY_TOKEN } });
    assert.equal(r3.status, 200);
    const j3 = await r3.json();
    assert.deepEqual(j3.models.map((m) => m.displayName), ['deepseek-v4-pro', 'deepseek-flash']);

    const r4 = await fetch(`${baseUrl}/v1beta/models?key=${encodeURIComponent(PROXY_TOKEN)}`);
    assert.equal(r4.status, 200);

    const r5 = await fetch(`${baseUrl}/v1beta/models`, { headers: { authorization: `Bearer ${PROXY_TOKEN}` } });
    assert.equal(r5.status, 200);
  });

  await test('model routing: gemini pro -> UPSTREAM_MODEL, gemini flash/lite -> UPSTREAM_SMALL_MODEL, 3p -> passthrough', async () => {
    upstreamHandler = (req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        model: req.body.model,
        choices: [{ message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }],
      }));
    };

    const cases = [
      ['gemini-3-pro-preview', 'deepseek-v4-pro'],
      ['gemini-2.5-pro', 'deepseek-v4-pro'],
      ['auto', 'deepseek-v4-pro'],
      ['gemini-3-flash-preview', 'deepseek-flash'],
      ['gemini-3.5-flash-lite', 'deepseek-flash'],
      ['flash-lite', 'deepseek-flash'],
      ['deepseek-chat', 'deepseek-chat'],
      ['anthropic%2Fclaude-sonnet-4', 'anthropic/claude-sonnet-4'],
    ];

    for (const [inModel, expected] of cases) {
      const r = await fetch(`${baseUrl}/v1beta/models/${inModel}:generateContent`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
        body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'hi' }] }] }),
      });
      assert.equal(r.status, 200);
      assert.equal(lastUpstreamReq.url, '/v1/chat/completions');
      assert.equal(lastUpstreamReq.headers.authorization, `Bearer ${UPSTREAM_KEY}`);
      assert.equal(lastUpstreamReq.body.model, expected, `routing ${inModel}`);
    }
  });

  await test('non-streaming generateContent translates systemInstruction, schema normalization, tool calls, reasoning, and usage', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        model: 'deepseek-v4-pro',
        choices: [{
          message: {
            role: 'assistant',
            reasoning_content: 'Let me check the file first.',
            content: 'Reading README.md.',
            tool_calls: [{
              id: 'call_abc',
              type: 'function',
              function: { name: 'read_file', arguments: '{"path":"README.md"}' },
            }],
          },
          finish_reason: 'tool_calls',
        }],
        usage: {
          prompt_tokens: 120,
          completion_tokens: 45,
          total_tokens: 165,
          completion_tokens_details: { reasoning_tokens: 15 },
        },
      }));
    };

    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({
        systemInstruction: { parts: [{ text: 'You are a coding agent.' }] },
        contents: [
          { role: 'user', parts: [{ text: 'Inspect README.md' }] },
        ],
        tools: [
          { googleSearch: {} },
          {
            functionDeclarations: [{
              name: 'read_file',
              description: 'Read a file',
              parameters: {
                type: 'OBJECT',
                nullable: false,
                properties: {
                  path: { type: 'STRING', description: 'Path', nullable: false },
                },
                required: ['path'],
              },
            }],
          },
        ],
        toolConfig: { functionCallingConfig: { mode: 'AUTO' } },
        generationConfig: { temperature: 0.2, topP: 0.9, maxOutputTokens: 2048, stopSequences: ['END'] },
      }),
    });

    assert.equal(r.status, 200);
    // Verify translated upstream request
    assert.equal(lastUpstreamReq.body.stream, false);
    assert.deepEqual(lastUpstreamReq.body.messages, [
      { role: 'system', content: 'You are a coding agent.' },
      { role: 'user', content: 'Inspect README.md' },
    ]);
    assert.equal(lastUpstreamReq.body.tools.length, 1);
    assert.deepEqual(lastUpstreamReq.body.tools[0], {
      type: 'function',
      function: {
        name: 'read_file',
        description: 'Read a file',
        parameters: {
          type: 'object',
          properties: { path: { type: 'string', description: 'Path' } },
          required: ['path'],
        },
      },
    });
    assert.equal(lastUpstreamReq.body.tool_choice, 'auto');
    assert.equal(lastUpstreamReq.body.temperature, 0.2);
    assert.equal(lastUpstreamReq.body.top_p, 0.9);
    assert.equal(lastUpstreamReq.body.max_tokens, 2048);
    assert.deepEqual(lastUpstreamReq.body.stop, ['END']);

    // Verify translated Gemini response
    const j = await r.json();
    assert.equal(j.candidates[0].finishReason, 'STOP');
    assert.deepEqual(j.candidates[0].content.parts, [
      { text: 'Let me check the file first.', thought: true },
      { text: 'Reading README.md.' },
      { functionCall: { id: 'call_abc', name: 'read_file', args: { path: 'README.md' } } },
    ]);
    assert.deepEqual(j.usageMetadata, {
      promptTokenCount: 120,
      candidatesTokenCount: 45,
      totalTokenCount: 165,
      thoughtsTokenCount: 15,
    });
  });

  await test('multi-turn tool history maps thought + functionCall + functionResponse (with missing IDs) cleanly', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        choices: [{ message: { role: 'assistant', content: 'Done.' }, finish_reason: 'stop' }],
      }));
    };

    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({
        contents: [
          { role: 'user', parts: [{ text: 'Run checks' }] },
          {
            role: 'model',
            parts: [
              { text: 'Thinking...', thought: true },
              { functionCall: { name: 'run_shell', args: { cmd: 'ls' } } },
            ],
          },
          {
            role: 'user',
            parts: [
              { functionResponse: { name: 'run_shell', response: { output: 'file.txt' } } },
              { text: 'Now summarize.' },
            ],
          },
        ],
      }),
    });

    assert.equal(r.status, 200);
    const msgs = lastUpstreamReq.body.messages;
    assert.equal(msgs.length, 4);
    assert.equal(msgs[1].role, 'assistant');
    assert.equal(msgs[1].content, null);
    assert.equal(msgs[1].reasoning_content, 'Thinking...');
    assert.equal(msgs[1].tool_calls.length, 1);
    const syntheticId = msgs[1].tool_calls[0].id;
    assert.ok(syntheticId.startsWith('call_'));
    assert.deepEqual(msgs[2], {
      role: 'tool',
      tool_call_id: syntheticId,
      content: '{"output":"file.txt"}',
    });
    assert.deepEqual(msgs[3], { role: 'user', content: 'Now summarize.' });
  });

  await test('JSON mode sets response_format=json_object and adds schema hint', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        choices: [{ message: { role: 'assistant', content: '{"ok":true}' }, finish_reason: 'stop' }],
      }));
    };

    const r = await fetch(`${baseUrl}/v1beta/models/flash-lite:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ text: 'Classify this' }] }],
        generationConfig: {
          responseMimeType: 'application/json',
          responseJsonSchema: { type: 'OBJECT', properties: { ok: { type: 'BOOLEAN' } } },
        },
      }),
    });

    assert.equal(r.status, 200);
    assert.equal(lastUpstreamReq.body.model, 'deepseek-flash');
    assert.deepEqual(lastUpstreamReq.body.response_format, { type: 'json_object' });
    assert.equal(lastUpstreamReq.body.messages[0].role, 'system');
    assert.match(lastUpstreamReq.body.messages[0].content, /valid JSON/i);
    assert.match(lastUpstreamReq.body.messages[0].content, /"type":"boolean"/);
  });

  await test('streaming SSE reassembles fragmented parallel tool calls, thinking, text, and trailing usage', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      const events = [
        { model: 'deepseek-v4-pro', choices: [{ delta: { reasoning_content: 'Step 1. ' } }] },
        { model: 'deepseek-v4-pro', choices: [{ delta: { content: 'Running two tools.' } }] },
        { model: 'deepseek-v4-pro', choices: [{ delta: { tool_calls: [{ index: 0, id: 'call_1', function: { name: 'read_file', arguments: '{"path":' } }] } }] },
        { model: 'deepseek-v4-pro', choices: [{ delta: { tool_calls: [{ index: 1, id: 'call_2', function: { name: 'list_dir', arguments: '{"dir":"."}' } }] } }] },
        { model: 'deepseek-v4-pro', choices: [{ delta: { tool_calls: [{ index: 0, function: { arguments: '"a.txt"}' } }] } }] },
        { model: 'deepseek-v4-pro', choices: [{ delta: {}, finish_reason: 'tool_calls' }] },
        { model: 'deepseek-v4-pro', choices: [], usage: { prompt_tokens: 50, completion_tokens: 30, total_tokens: 80 } },
      ];
      for (const e of events) res.write(`data: ${JSON.stringify(e)}\n\n`);
      res.write('data: [DONE]\n\n');
      res.end();
    };

    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:streamGenerateContent?alt=sse`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'Check files' }] }] }),
    });

    assert.equal(r.status, 200);
    assert.equal(lastUpstreamReq.body.stream, true);
    assert.deepEqual(lastUpstreamReq.body.stream_options, { include_usage: true });
    assert.match(r.headers.get('content-type') || '', /text\/event-stream/);

    const text = await r.text();
    const payloads = text
      .split(/\r?\n\r?\n/)
      .filter((blk) => blk.startsWith('data: '))
      .map((blk) => JSON.parse(blk.slice(6)));

    assert.equal(payloads.length, 4);
    assert.deepEqual(payloads[0].candidates[0].content.parts, [{ text: 'Step 1. ', thought: true }]);
    assert.deepEqual(payloads[1].candidates[0].content.parts, [{ text: 'Running two tools.' }]);
    assert.equal(payloads[2].candidates[0].finishReason, 'STOP');
    assert.deepEqual(payloads[2].candidates[0].content.parts, [
      { functionCall: { id: 'call_1', name: 'read_file', args: { path: 'a.txt' } } },
      { functionCall: { id: 'call_2', name: 'list_dir', args: { dir: '.' } } },
    ]);
    assert.deepEqual(payloads[3].usageMetadata, {
      promptTokenCount: 50,
      candidatesTokenCount: 30,
      totalTokenCount: 80,
    });
  });

  await test(':countTokens returns a positive totalTokens estimate', async () => {
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:countTokens`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'hello world 1234567890' }] }] }),
    });
    assert.equal(r.status, 200);
    const j = await r.json();
    assert.equal(typeof j.totalTokens, 'number');
    assert.ok(j.totalTokens > 0);
  });

  await test('upstream 429 error propagates with Gemini error envelope', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(429, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'Rate limit exceeded' } }));
    };

    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'hi' }] }] }),
    });
    assert.equal(r.status, 429);
    const j = await r.json();
    assert.equal(j.error.code, 429);
    assert.equal(j.error.status, 'RESOURCE_EXHAUSTED');
    assert.equal(j.error.message, 'Rate limit exceeded');
  });

  await test('malformed percent-encoding returns 400 and does not crash daemon (#78)', async () => {
    const r = await fetch(`${baseUrl}/v1beta/models/gemini%ZZ:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'hi' }] }] }),
    });
    assert.equal(r.status, 400);
    const h = await fetch(`${baseUrl}/healthz`);
    assert.equal(h.status, 200);
  });

  await test('non-object JSON body (null) returns 400 and does not crash daemon (#78)', async () => {
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: 'null',
    });
    assert.equal(r.status, 400);
    const h = await fetch(`${baseUrl}/healthz`);
    assert.equal(h.status, 200);
  });

  await test('primitive tool parameters, non-string mimeType, and __proto__ keys are handled safely (#78)', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        id: 'cmpl-safe',
        model: 'deepseek-v4-pro',
        choices: [{ index: 0, message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }],
      }));
    };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ inlineData: { mimeType: 123, data: 'abc' } }] }],
        tools: [{
          functionDeclarations: [
            { name: 'bad_params', parameters: true },
            { name: 'proto_test', parameters: JSON.parse('{"type":"OBJECT","properties":{"__proto__":{"type":"STRING"},"ok":{"type":"STRING"}}}') },
          ],
        }],
      }),
    });
    assert.equal(r.status, 200);
    assert.deepEqual(lastUpstreamReq.body.tools[0].function.parameters, { type: 'object', properties: {} });
    assert.equal(Object.hasOwn(lastUpstreamReq.body.tools[1].function.parameters.properties, '__proto__'), false);
    assert.deepEqual(lastUpstreamReq.body.tools[1].function.parameters.properties.ok, { type: 'string' });
  });

  await test('deeply nested tool schema (>32 levels) returns 400 without stack overflow (#78)', async () => {
    let deep = { type: 'STRING' };
    for (let i = 0; i < 40; i++) deep = { type: 'OBJECT', properties: { a: deep } };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ text: 'hi' }] }],
        tools: [{ functionDeclarations: [{ name: 'deep', parameters: deep }] }],
      }),
    });
    assert.equal(r.status, 400);
  });

  await test('upstream HTTP 307 redirect is rejected (no redirect SSRF) (#78)', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(307, { location: `http://127.0.0.1:${proxyPort}/healthz` });
      res.end();
    };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'hi' }] }] }),
    });
    assert.equal(r.status, 502);
  });

  await test('malformed JSON body returns 400 and keeps proxy healthy (#84)', async () => {
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: '{not valid json',
    });
    assert.equal(r.status, 400);
    const h = await fetch(`${baseUrl}/healthz`);
    assert.equal(h.status, 200);
  });

  await test('oversized upstream SSE line (>4 MB) fails cleanly without crashing proxy (#84)', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      const big = 'x'.repeat(4 * 1024 * 1024 + 1024);
      res.write(`data: ${big}\n\n`);
      res.end();
    };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:streamGenerateContent?alt=sse`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'big sse' }] }] }),
    });
    assert.equal(r.status, 200);
    const body = await r.text();
    assert.match(body, /Upstream SSE line too large/);
    const h = await fetch(`${baseUrl}/healthz`);
    assert.equal(h.status, 200);
  });

  await test('upstream stream exceeding MAX_TOOL_CALLS (128) emits error event without crashing proxy (#84)', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      for (let i = 0; i <= 130; i++) {
        res.write(`data: ${JSON.stringify({
          model: 'deepseek-v4-pro',
          choices: [{ delta: { tool_calls: [{ index: i, id: `call_${i}`, function: { name: 't', arguments: '{}' } }] } }],
        })}\n\n`);
      }
      res.write('data: [DONE]\n\n');
      res.end();
    };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:streamGenerateContent?alt=sse`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'many tools' }] }] }),
    });
    assert.equal(r.status, 200);
    const body = await r.text();
    assert.match(body, /Too many tool calls/);
    const h = await fetch(`${baseUrl}/healthz`);
    assert.equal(h.status, 200);
  });

  await test('non-image inlineData mimeType falls back safely to text marker (#84)', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        choices: [{ message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }],
      }));
    };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({
        contents: [{ role: 'user', parts: [{ inlineData: { mimeType: 'application/pdf', data: 'JVBERi0=' } }] }],
      }),
    });
    assert.equal(r.status, 200);
    assert.match(String(lastUpstreamReq.body.messages[0].content), /application\/pdf/);
  });

  await test('client disconnect mid-stream aborts cleanly and keeps proxy healthy (#84)', async () => {
    let upstreamClosed = false;
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      res.write(`data: ${JSON.stringify({ model: 'deepseek-v4-pro', choices: [{ delta: { content: 'chunk1' } }] })}\n\n`);
      res.on('close', () => { upstreamClosed = true; });
    };
    const ac = new AbortController();
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:streamGenerateContent?alt=sse`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN },
      body: JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'stream' }] }] }),
      signal: ac.signal,
    });
    const reader = r.body.getReader();
    const first = await reader.read();
    assert.equal(first.done, false);
    ac.abort();
    await new Promise((resolve) => setTimeout(resolve, 150));
    assert.equal(upstreamClosed, true);
    const h = await fetch(`${baseUrl}/healthz`);
    assert.equal(h.status, 200);
  });

  // #97: limits, slow clients, and what is passed on from upstream
  const POST = { method: 'POST', headers: { 'content-type': 'application/json', 'x-goog-api-key': PROXY_TOKEN } };
  const HI = JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'hi' }] }] });
  const generate = (opts = {}) => fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:generateContent`, { ...POST, body: HI, ...opts });
  const answerOk = (_req, res) => {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ choices: [{ message: { role: 'assistant', content: 'ok' }, finish_reason: 'stop' }] }));
  };
  const until = async (cond, what) => {
    for (let i = 0; i < 200; i++) {
      if (cond()) return;
      await new Promise((r) => setTimeout(r, 25));
    }
    throw new Error(`timed out waiting for ${what}`);
  };
  // a request whose path and Host header go out exactly as given
  const rawGet = (target, headers) => new Promise((resolve, reject) => {
    const r = http.request({ host: '127.0.0.1', port: proxyPort, path: target, headers }, (res) => {
      res.resume();
      res.on('end', () => resolve(res.statusCode));
    });
    r.on('error', reject);
    r.end();
  });

  await test('only its own Host names are served, and //host/path is not taken for a path (#97)', async () => {
    assert.equal(await rawGet('/healthz', { host: `127.0.0.1:${proxyPort}` }), 200);
    assert.equal(await rawGet('/healthz', { host: `localhost:${proxyPort}` }), 200);
    assert.equal(await rawGet('/healthz', { host: 'evil.example' }), 403);
    assert.equal(await rawGet('/healthz', { host: `evil.example:${proxyPort}` }), 403);
    assert.equal(await rawGet('//evil.example/healthz', {}), 400);
    assert.equal(await rawGet('/\\evil.example/healthz', {}), 400);
    assert.equal(await rawGet('http://evil.example/healthz', {}), 400);
  });

  await test('one request too many at once gets 503 with Retry-After, and a slot comes free again (#97)', async () => {
    const waiting = [];
    upstreamHandler = (req, res) => { waiting.push([req, res]); };
    const held = Array.from({ length: 16 }, () => generate());
    await until(() => waiting.length === 16, '16 requests upstream');
    const extra = await generate();
    assert.equal(extra.status, 503);
    assert.equal(extra.headers.get('retry-after'), '1');
    assert.equal((await extra.json()).error.status, 'UNAVAILABLE');
    upstreamHandler = answerOk;
    for (const [req, res] of waiting) answerOk(req, res);
    for (const r of await Promise.all(held)) assert.equal(r.status, 200);
    assert.equal((await generate()).status, 200);
  });

  await test('request bodies are held up to 40 MB in all; small requests still pass (#97)', async () => {
    const waiting = [];
    upstreamHandler = (req, res) => { waiting.push([req, res]); };
    const big = JSON.stringify({ contents: [{ role: 'user', parts: [{ text: 'x'.repeat(19 * 1024 * 1024) }] }] });
    const held = [generate({ body: big }), generate({ body: big })];
    await until(() => waiting.length === 2, 'two big requests upstream');
    const third = await generate({ body: big });
    assert.equal(third.status, 503);
    upstreamHandler = answerOk;
    assert.equal((await generate()).status, 200);
    for (const [req, res] of waiting) answerOk(req, res);
    for (const r of await Promise.all(held)) assert.equal(r.status, 200);
    assert.equal((await generate({ body: big })).status, 200);
  });

  await test('clients that leave halfway through a body do not use up the slots (#97)', async () => {
    for (let i = 0; i < 20; i++) {
      await new Promise((resolve) => {
        const r = http.request({
          host: '127.0.0.1', port: proxyPort, method: 'POST', path: '/v1beta/models/deepseek-v4-pro:generateContent',
          headers: { 'x-goog-api-key': PROXY_TOKEN, 'content-length': 100000 },
        });
        r.on('error', () => {});
        r.on('close', resolve);
        r.write('{"contents":', () => setTimeout(() => r.destroy(), 10));
      });
    }
    upstreamHandler = answerOk;
    await new Promise((r) => setTimeout(r, 100));
    const all = await Promise.all(Array.from({ length: 16 }, () => generate()));
    assert.deepEqual(all.map((r) => r.status), Array(16).fill(200));
  });

  await test('a client that reads slowly holds the upstream back, and still gets everything (#97)', async () => {
    const total = 600;
    let sent = 0;
    upstreamHandler = async (_req, res) => {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      for (; sent < total; sent++) {
        const evt = { choices: [{ delta: { content: `${sent}:${'y'.repeat(64 * 1024)}` } }] };
        if (!res.write(`data: ${JSON.stringify(evt)}\n\n`)) await new Promise((r) => res.once('drain', r));
      }
      res.end('data: [DONE]\n\n');
    };
    const res = await new Promise((resolve, reject) => {
      const r = http.request({
        host: '127.0.0.1', port: proxyPort, method: 'POST', headers: POST.headers,
        path: '/v1beta/models/deepseek-v4-pro:streamGenerateContent?alt=sse',
      }, resolve);
      r.on('error', reject);
      r.end(HI);
    });
    res.pause();
    let before = -1;
    while (sent !== before) {   // nothing is read here, so it has to stop by itself
      before = sent;
      await new Promise((r) => setTimeout(r, 400));
    }
    assert.ok(sent < total, `the proxy took all ${total} chunks (38 MB) from upstream for a client that read none`);
    let text = '';
    res.setEncoding('utf8');
    for await (const c of res) text += c;
    const seen = [...text.matchAll(/"text":"(\d+):/g)].map((m) => Number(m[1]));
    assert.deepEqual(seen, Array.from({ length: total }, (_, i) => i));
  });

  await test('"data: null" and malformed tool_calls in a stream are skipped, not fatal (#97)', async () => {
    upstreamHandler = (_req, res) => {
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      res.write('data: null\n\ndata: 5\n\n');
      res.write(`data: ${JSON.stringify({ choices: [{ delta: { content: 'fine', tool_calls: [null, 7, { index: 0, id: 'c1', function: { name: 'ls', arguments: '{}' } }, { index: 0, function: null }] } }] })}\n\n`);
      res.end(`data: ${JSON.stringify({ choices: [{ delta: null, finish_reason: 'tool_calls' }] })}\n\ndata: [DONE]\n\n`);
    };
    const r = await fetch(`${baseUrl}/v1beta/models/deepseek-v4-pro:streamGenerateContent?alt=sse`, { ...POST, body: HI });
    const parts = (await r.text()).split(/\r?\n\r?\n/).filter(Boolean)
      .flatMap((b) => JSON.parse(b.slice(6)).candidates?.[0]?.content?.parts ?? [{ broken: b }]);
    assert.deepEqual(parts, [{ text: 'fine' }, { functionCall: { id: 'c1', name: 'ls', args: {} } }]);
  });

  await test('an upstream error is passed on short, on one line, without the key, and as an error status (#97)', async () => {
    upstreamHandler = (_req, res) => { res.writeHead(500, { 'content-type': 'text/html' }); res.end('e'.repeat(5 * 1024 * 1024)); };
    let r = await generate();
    assert.equal(r.status, 500);
    assert.ok((await r.text()).length < 2200);

    upstreamHandler = (req, res) => {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: `Bad key\n\u001b[31m${req.headers.authorization}` } }));
    };
    r = await generate();
    assert.equal(r.status, 401);
    assert.equal((await r.json()).error.message, 'Bad key [31mBearer [key]');

    upstreamHandler = (_req, res) => { res.writeHead(304); res.end(); };
    r = await generate();
    assert.equal(r.status, 502);
    assert.equal((await r.json()).error.message, 'Upstream answered HTTP 304');
  });

  await test('empty PROXY_TOKEN fails closed on startup (#78)', async () => {
    const failPort = await getFreePort();
    const exitCode = await new Promise((resolve) => {
      const p = spawn(process.execPath, [proxyPath], {
        env: {
          ...process.env,
          PROXY_HOST: '127.0.0.1',
          PROXY_PORT: String(failPort),
          PROXY_TOKEN: '',
          UPSTREAM_BASE_URL: `http://127.0.0.1:${upstreamPort}/v1`,
          UPSTREAM_MODEL: 'deepseek-v4-pro',
        },
        stdio: 'ignore',
      });
      p.on('exit', (code) => resolve(code));
    });
    assert.notEqual(exitCode, 0);
  });
} finally {
  proxyProc.kill('SIGTERM');
  upstreamServer.close();
  fs.rmSync(tmpDir, { recursive: true, force: true });
}

if (proxyStderr) console.error('proxy stderr:\n' + proxyStderr);
console.log(`\npassed: ${passed}  failed: ${failed}`);
process.exit(failed ? 1 : 0);
