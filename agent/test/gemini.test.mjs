import './fixtures/in-process-device-tool.mjs';

import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { tmpdir } from 'node:os';
import { DEFAULT_GEMINI_MODEL, DEFAULT_OPENAI_MODEL, geminiApiKey, modelConfig, safeModelError } from '../model-config.mjs';
import { PiSession } from '../pi-session.mjs';
import { PhoneTask } from '../task-runner.mjs';
import { verifyResult } from '../verify-result.mjs';
import { answerCurrentScreen } from '../answer-current-screen.mjs';
import { NodeStreamableHTTPServerTransport } from '@modelcontextprotocol/node';
import { createServer } from '../../src/tools.mjs';

const root = resolve(import.meta.dirname, '../..');
const TINY_PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64');
const TINY_JPEG_B64 = '/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q==';

function restoreEnv(before) {
  for (const key of Object.keys(process.env)) if (!(key in before)) delete process.env[key];
  Object.assign(process.env, before);
}

function clearModelEnv() {
  for (const key of [
    'POKI_AGENT_AUTH', 'POKI_AGENT_MODEL', 'POKI_AGENT_SERVICE_TIER',
    'OPENAI_API_KEY', 'OPENAI_BASE_URL',
    'GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GEMINI_BASE_URL',
    'POKI_IPHONE_PASSCODE',
  ]) delete process.env[key];
}

function writeGeminiSse(res, chunks) {
  res.writeHead(200, { 'content-type': 'text/event-stream' });
  for (const chunk of chunks) res.write(`data: ${JSON.stringify(chunk)}\n\n`);
  res.end();
}

function runPoki(args, env = {}) {
  return new Promise((resolveRun, reject) => {
    const clean = { ...process.env };
    for (const key of ['POKI_AGENT_AUTH', 'POKI_AGENT_MODEL', 'POKI_AGENT_SERVICE_TIER', 'OPENAI_API_KEY', 'OPENAI_BASE_URL', 'GEMINI_API_KEY', 'GOOGLE_API_KEY', 'GEMINI_BASE_URL']) {
      delete clean[key];
    }
    const child = spawn(join(root, 'bin/poki'), args, { cwd: root, env: { ...clean, ...env }, stdio: ['ignore', 'pipe', 'pipe'] });
    let output = '';
    child.stdout.on('data', data => { output += data; });
    child.stderr.on('data', data => { output += data; });
    child.on('error', reject);
    child.on('close', code => resolveRun({ code, output }));
  });
}

test('Gemini auth selection, defaults, and OpenAI/ChatGPT precedence', t => {
  const before = { ...process.env };
  t.after(() => restoreEnv(before));

  clearModelEnv();
  assert.deepEqual(modelConfig(), { auth: 'chatgpt', model: DEFAULT_OPENAI_MODEL, serviceTier: 'priority', baseUrl: undefined });

  process.env.GEMINI_API_KEY = '  AIza-test-gemini-key  ';
  assert.equal(geminiApiKey(), 'AIza-test-gemini-key');
  assert.deepEqual(modelConfig(), { auth: 'gemini', model: DEFAULT_GEMINI_MODEL, serviceTier: undefined, baseUrl: undefined });

  delete process.env.GEMINI_API_KEY;
  process.env.GOOGLE_API_KEY = 'AIza-test-google-key';
  assert.equal(geminiApiKey(), 'AIza-test-google-key');
  assert.deepEqual(modelConfig(), { auth: 'gemini', model: DEFAULT_GEMINI_MODEL, serviceTier: undefined, baseUrl: undefined });

  process.env.GEMINI_API_KEY = 'AIza-preferred-key';
  assert.equal(geminiApiKey(), 'AIza-preferred-key');

  // OpenAI key keeps auto-detect precedence unless gemini auth is explicitly requested.
  process.env.OPENAI_API_KEY = 'sk-test-openai';
  assert.deepEqual(modelConfig(), { auth: 'api-key', model: DEFAULT_OPENAI_MODEL, serviceTier: 'priority', baseUrl: undefined });

  process.env.POKI_AGENT_AUTH = 'gemini';
  assert.deepEqual(modelConfig(), { auth: 'gemini', model: DEFAULT_GEMINI_MODEL, serviceTier: undefined, baseUrl: undefined });

  process.env.POKI_AGENT_MODEL = 'gemini-2.5-flash';
  assert.equal(modelConfig().model, 'gemini-2.5-flash');
  assert.equal(modelConfig({ model: 'gemini-4-argon' }).model, 'gemini-4-argon');

  process.env.POKI_AGENT_SERVICE_TIER = 'priority';
  assert.equal(modelConfig().serviceTier, undefined);

  process.env.POKI_AGENT_SERVICE_TIER = 'invalid-tier';
  assert.throws(() => modelConfig(), /Invalid service tier/);
  delete process.env.POKI_AGENT_SERVICE_TIER;

  delete process.env.OPENAI_API_KEY;
  process.env.POKI_AGENT_AUTH = 'chatgpt';
  delete process.env.POKI_AGENT_MODEL;
  assert.deepEqual(modelConfig(), { auth: 'chatgpt', model: DEFAULT_OPENAI_MODEL, serviceTier: 'priority', baseUrl: undefined });

  assert.throws(() => modelConfig({ auth: 'anthropic' }), /api-key, chatgpt, or gemini/);
  assert.throws(() => modelConfig({ auth: 'gemini', model: '' }), /Gemini model/);
});

test('GEMINI_BASE_URL validation enforces official Gemini API or loopback HTTP in gemini mode', t => {
  const before = { ...process.env };
  t.after(() => restoreEnv(before));

  clearModelEnv();
  process.env.GEMINI_API_KEY = 'AIza-base-url-test';

  for (const allowed of [
    'https://generativelanguage.googleapis.com/v1beta',
    'https://generativelanguage.googleapis.com/v1beta/',
    'https://generativelanguage.googleapis.com/v1',
    'https://generativelanguage.googleapis.com/v1/',
    'https://generativelanguage.googleapis.com/v1alpha',
    'http://127.0.0.1:8787/v1beta',
    'http://localhost:8787/v1beta',
    'http://[::1]:8787/v1beta',
  ]) {
    process.env.GEMINI_BASE_URL = allowed;
    assert.equal(modelConfig({ auth: 'gemini' }).baseUrl, allowed, `Should allow ${allowed}`);
  }

  for (const rejected of [
    'https://evil.example.com/v1beta',
    'http://generativelanguage.googleapis.com/v1beta',
    'http://127.0.0.1.evil.com/v1beta',
    'https://127.0.0.1:8787/v1beta',
    'https://user:pass@generativelanguage.googleapis.com/v1beta',
    'https://generativelanguage.googleapis.com/v1beta?key=leak',
    'https://generativelanguage.googleapis.com/v1beta#frag',
    'https://generativelanguage.googleapis.com/v1beta/../v2',
    'not-a-valid-url',
  ]) {
    process.env.GEMINI_BASE_URL = rejected;
    assert.throws(() => modelConfig({ auth: 'gemini' }), /GEMINI_BASE_URL/, `Should reject ${rejected}`);
  }

  // Cross-mode rejection.
  process.env.GEMINI_BASE_URL = 'http://127.0.0.1:8787/v1beta';
  assert.throws(() => modelConfig({ auth: 'api-key' }), /GEMINI_BASE_URL.*requires gemini mode/);
  assert.throws(() => modelConfig({ auth: 'chatgpt' }), /GEMINI_BASE_URL.*requires gemini mode/);

  delete process.env.GEMINI_BASE_URL;
  process.env.OPENAI_BASE_URL = 'http://127.0.0.1:8787/v1';
  assert.throws(() => modelConfig({ auth: 'gemini' }), /OPENAI_BASE_URL.*requires api-key mode/);
});

test('safeModelError redacts GEMINI_API_KEY, GOOGLE_API_KEY, OPENAI_API_KEY, and passcode', t => {
  const before = { ...process.env };
  t.after(() => restoreEnv(before));

  clearModelEnv();
  process.env.GEMINI_API_KEY = 'AIzaSy+Gemini/Secret=1';
  process.env.GOOGLE_API_KEY = 'AIzaSy+Google/Secret=2';
  process.env.OPENAI_API_KEY = 'sk-openai-secret-3';
  process.env.POKI_IPHONE_PASSCODE = '246810';

  const raw = new Error(
    `Failed with ${process.env.GEMINI_API_KEY} and url=${encodeURIComponent(process.env.GEMINI_API_KEY)} `
    + `fallback=${process.env.GOOGLE_API_KEY} (${encodeURIComponent(process.env.GOOGLE_API_KEY)}) `
    + `openai=${process.env.OPENAI_API_KEY} code=${process.env.POKI_IPHONE_PASSCODE}`
  );
  const redacted = safeModelError(raw);
  for (const secret of [
    process.env.GEMINI_API_KEY,
    encodeURIComponent(process.env.GEMINI_API_KEY),
    process.env.GOOGLE_API_KEY,
    encodeURIComponent(process.env.GOOGLE_API_KEY),
    process.env.OPENAI_API_KEY,
    process.env.POKI_IPHONE_PASSCODE,
  ]) {
    assert.ok(!redacted.includes(secret), `Secret leaked: ${secret}`);
  }
  assert.match(redacted, /\[redacted\]/);
});

test('Gemini protocol: default model streaming, screenshots, tool calls, thought signatures, and tool contract', { timeout: 20000 }, async t => {
  const directory = await mkdtemp(join(tmpdir(), 'poki-gemini-test-'));
  const localPng = join(directory, 'observation.png');
  await writeFile(localPng, TINY_PNG);
  const secret = 'AIzaSyFakeLocalGeminiSecretKey';
  const before = { ...process.env };
  const originalFetch = globalThis.fetch;
  const requests = [], warnings = [], messages = [], responses = [], requestEvents = [], toolCalls = [];

  const server = http.createServer(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    requests.push({ url: req.url, headers: req.headers, body });
    assert.equal(req.headers['x-goog-api-key'], secret);
    assert.ok(!req.url.includes(secret), 'API key must travel in header, never query string');
    assert.equal(req.url, `/v1beta/models/${DEFAULT_GEMINI_MODEL}:streamGenerateContent?alt=sse`);
    assert.equal(body.service_tier, undefined);

    if (requests.length === 1) {
      writeGeminiSse(res, [
        {
          responseId: 'resp_gem_1',
          modelVersion: DEFAULT_GEMINI_MODEL,
          candidates: [{ content: { role: 'model', parts: [{ thought: true, text: 'Need a fresh screenshot.' }] } }],
        },
        {
          responseId: 'resp_gem_1',
          modelVersion: DEFAULT_GEMINI_MODEL,
          candidates: [{
            content: {
              role: 'model',
              parts: [{ functionCall: { id: 'call_shot_1', name: 'capture_screen', args: { reason: 'check' } }, thoughtSignature: 'c2lnbmF0dXJl' }],
            },
          }],
        },
        {
          responseId: 'resp_gem_1',
          modelVersion: DEFAULT_GEMINI_MODEL,
          candidates: [{ content: { role: 'model', parts: [] }, finishReason: 'STOP' }],
          usageMetadata: { promptTokenCount: 120, candidatesTokenCount: 18, thoughtsTokenCount: 12, cachedContentTokenCount: 20, totalTokenCount: 150 },
        },
      ]);
      return;
    }

    writeGeminiSse(res, [
      {
        responseId: 'resp_gem_2',
        modelVersion: DEFAULT_GEMINI_MODEL,
        candidates: [{ content: { role: 'model', parts: [{ text: 'DONE' }] } }],
      },
      {
        responseId: 'resp_gem_2',
        modelVersion: DEFAULT_GEMINI_MODEL,
        candidates: [{ content: { role: 'model', parts: [] }, finishReason: 'STOP' }],
        usageMetadata: { promptTokenCount: 200, candidatesTokenCount: 10, thoughtsTokenCount: 0, cachedContentTokenCount: 50, totalTokenCount: 210 },
      },
    ]);
  });

  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;
  clearModelEnv();
  process.env.GEMINI_API_KEY = secret;
  process.env.GEMINI_BASE_URL = `${base}/v1beta`;
  globalThis.fetch = (url, options) => {
    assert.equal(new URL(typeof url === 'string' ? url : url.url ?? url).origin, base, 'Protocol tests must never contact a live provider');
    return originalFetch(url, options);
  };

  // Auto-detects auth='gemini' and default model without passing auth/model explicitly.
  const session = new PiSession({ evidenceDirectory: directory });
  t.after(async () => {
    session.close();
    globalThis.fetch = originalFetch;
    restoreEnv(before);
    server.closeAllConnections();
    await new Promise(resolveClose => server.close(resolveClose));
    await rm(directory, { recursive: true, force: true });
  });

  session.on('warning', warning => warnings.push(warning));
  session.on('request', reqEvent => requestEvents.push(reqEvent));
  session.on('response', respEvent => responses.push(respEvent));

  const done = new Promise((resolveDone, reject) => {
    session.on('disconnected', reject);
    session.on('message', message => {
      messages.push(message);
      if (message.method === 'item/tool/call') {
        toolCalls.push(message.params);
        session.send({
          id: message.id,
          result: {
            success: true,
            contentItems: [
              { type: 'inputText', text: 'Captured screen' },
              { type: 'inputImage', imageUrl: `data:image/png;base64,${TINY_PNG.toString('base64')}` },
            ],
          },
        });
      }
      if (message.method === 'turn/completed') resolveDone(message.params.turn);
    });
  });

  await session.open();
  assert.equal(session.provider, 'google');
  assert.equal(session.config.auth, 'gemini');
  assert.equal(session.config.model, DEFAULT_GEMINI_MODEL);

  const { thread } = await session.request('thread/start', {
    developerInstructions: 'Use capture_screen once, then reply DONE.',
    dynamicTools: [{
      name: 'capture_screen',
      description: 'Capture a screenshot from the device',
      inputSchema: { type: 'object', properties: { reason: { type: 'string' } }, required: ['reason'], additionalProperties: false },
    }],
  });

  await session.request('turn/start', {
    threadId: thread.id,
    effort: 'low',
    input: [
      { type: 'text', text: 'Inspect the phone screen.' },
      { type: 'localImage', path: localPng },
      { type: 'image', url: `data:image/jpeg;base64,${TINY_JPEG_B64}` },
    ],
  });

  const turn = await done;
  assert.equal(turn.status, 'completed', turn.error?.message);
  assert.equal(warnings.length, 0);
  assert.equal(requests.length, 2);
  assert.deepEqual(toolCalls, [{ tool: 'capture_screen', arguments: { reason: 'check' } }]);

  // Verify request 1 payload: systemInstruction, tools, thinkingConfig, and both initial images.
  const firstBody = requests[0].body;
  assert.match(JSON.stringify(firstBody.systemInstruction), /Use capture_screen once/);
  assert.deepEqual(firstBody.tools[0].functionDeclarations.map(fn => fn.name), ['capture_screen']);
  assert.equal(firstBody.generationConfig?.thinkingConfig?.thinkingLevel, 'LOW');
  const firstUserParts = firstBody.contents[0].parts;
  assert.ok(firstUserParts.some(part => part.inlineData?.mimeType === 'image/png' && part.inlineData?.data === TINY_PNG.toString('base64')));
  assert.ok(firstUserParts.some(part => part.inlineData?.mimeType === 'image/jpeg' && part.inlineData?.data === TINY_JPEG_B64));

  // Verify request 2 payload: preserved thoughtSignature and multimodal functionResponse screenshot.
  const secondContents = requests[1].body.contents;
  const modelTurn = secondContents.find(content => content.role === 'model');
  assert.ok(modelTurn.parts.some(part => part.functionCall?.name === 'capture_screen' && part.thoughtSignature === 'c2lnbmF0dXJl'));
  const toolTurn = secondContents.at(-1);
  const fnResp = toolTurn.parts.find(part => part.functionResponse)?.functionResponse;
  assert.equal(fnResp.name, 'capture_screen');
  assert.equal(fnResp.response.output, 'Captured screen');
  assert.ok(fnResp.parts.some(part => part.inlineData?.mimeType === 'image/png' && part.inlineData?.data === TINY_PNG.toString('base64')));

  // Verify emitted events & metrics (thinking text must not leak into agentMessage).
  const agentTexts = messages.filter(message => message.method === 'item/completed').map(message => message.params.item.text);
  assert.deepEqual(agentTexts, ['DONE']);
  assert.equal(requestEvents.length, 2);
  assert.equal(requestEvents[0].effort, 'low');
  assert.equal(requestEvents[0].serviceTier, null);
  assert.equal(responses.length, 2);
  assert.equal(responses[0].inputTokens, 120);
  assert.equal(responses[0].cachedInputTokens, 20);
  assert.equal(responses[0].outputTokens, 30);
  assert.ok(typeof responses[0].firstDeltaMilliseconds === 'number' && responses[0].firstDeltaMilliseconds >= 0);

  // Verify evidence files contain no secrets and record requests + responses.
  const evidenceFiles = (await readdir(directory)).filter(name => name.endsWith('.jsonl')).sort();
  assert.deepEqual(evidenceFiles, ['requests.jsonl', 'responses.jsonl']);
  const evidence = (await Promise.all(evidenceFiles.map(name => readFile(join(directory, name), 'utf8')))).join('');
  assert.ok(!evidence.includes(secret) && !JSON.stringify(messages).includes(secret));
  assert.match(evidence, /resp_gem_1/);

  // Verify tool-contract enforcement rejects undeclared built-in or function tools on Gemini payloads.
  await assert.rejects(
    session.session.agent.onPayload({
      model: DEFAULT_GEMINI_MODEL,
      contents: [],
      config: { tools: [{ functionDeclarations: [{ name: 'capture_screen' }] }, { googleSearch: {} }] },
    }),
    /pi tools do not match Poki/
  );
  await assert.rejects(
    session.session.agent.onPayload({
      model: DEFAULT_GEMINI_MODEL,
      contents: [],
      config: { tools: [{ functionDeclarations: [{ name: 'capture_screen' }, { name: 'unexpected_tool' }] }] },
    }),
    /pi tools do not match Poki/
  );
});

test('Gemini protocol: GOOGLE_API_KEY fallback and gemini-2.5-flash thinkingBudget + tool screenshot turn', { timeout: 20000 }, async t => {
  const secret = 'AIzaSyFakeGoogleApiKeyFallback';
  const before = { ...process.env };
  const originalFetch = globalThis.fetch;
  const requests = [], requestEvents = [];

  const server = http.createServer(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    requests.push({ url: req.url, headers: req.headers, body });
    assert.equal(req.headers['x-goog-api-key'], secret);
    assert.equal(req.url, '/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse');

    if (requests.length === 1) {
      writeGeminiSse(res, [{
        responseId: 'resp_25_1',
        modelVersion: 'gemini-2.5-flash',
        candidates: [{ content: { role: 'model', parts: [{ functionCall: { name: 'take_shot', args: {} } }] }, finishReason: 'STOP' }],
        usageMetadata: { promptTokenCount: 50, candidatesTokenCount: 5, totalTokenCount: 55 },
      }]);
      return;
    }
    writeGeminiSse(res, [{
      responseId: 'resp_25_2',
      modelVersion: 'gemini-2.5-flash',
      candidates: [{ content: { role: 'model', parts: [{ text: 'READY_25' }] }, finishReason: 'STOP' }],
      usageMetadata: { promptTokenCount: 80, candidatesTokenCount: 5, totalTokenCount: 85 },
    }]);
  });

  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;
  clearModelEnv();
  process.env.GOOGLE_API_KEY = secret;
  process.env.GEMINI_BASE_URL = `${base}/v1beta`;
  globalThis.fetch = (url, options) => {
    assert.equal(new URL(typeof url === 'string' ? url : url.url ?? url).origin, base);
    return originalFetch(url, options);
  };

  const session = new PiSession({ model: 'gemini-2.5-flash' });
  t.after(async () => {
    session.close();
    globalThis.fetch = originalFetch;
    restoreEnv(before);
    server.closeAllConnections();
    await new Promise(resolveClose => server.close(resolveClose));
  });
  session.on('request', event => requestEvents.push(event));

  const texts = [];
  const done = new Promise((resolveDone, reject) => {
    session.on('disconnected', reject);
    session.on('message', message => {
      if (message.method === 'item/tool/call') {
        session.send({
          id: message.id,
          result: {
            success: true,
            contentItems: [{ type: 'inputImage', imageUrl: `data:image/png;base64,${TINY_PNG.toString('base64')}` }],
          },
        });
      }
      if (message.method === 'item/completed') texts.push(message.params.item.text);
      if (message.method === 'turn/completed') resolveDone(message.params.turn);
    });
  });

  await session.open();
  const { thread } = await session.request('thread/start', {
    developerInstructions: 'Take a shot then reply READY_25.',
    dynamicTools: [{ name: 'take_shot', description: 'Take screenshot', inputSchema: { type: 'object', properties: {}, additionalProperties: false } }],
  });
  await session.request('turn/start', { threadId: thread.id, effort: 'low', input: [{ type: 'text', text: 'Go.' }] });

  const turn = await done;
  assert.equal(turn.status, 'completed', turn.error?.message);
  assert.deepEqual(texts, ['READY_25']);
  assert.equal(requests[0].body.generationConfig?.thinkingConfig?.thinkingBudget, 2048);
  assert.equal(requestEvents[0].effort, '2048');
  // Gemini 2.5 sends tool images in a follow-up user turn with inlineData.
  const imageTurn = requests[1].body.contents.at(-1);
  assert.equal(imageTurn.role, 'user');
  assert.ok(imageTurn.parts.some(part => part.inlineData?.mimeType === 'image/png' && part.inlineData?.data === TINY_PNG.toString('base64')));
});

test('Gemini protocol: auth errors redact keys and missing keys fail before opening runtime', { timeout: 20000 }, async t => {
  const before = { ...process.env };
  const originalFetch = globalThis.fetch;
  const secret = 'AIzaSyFakeErrorLeakKey999';
  const server = http.createServer(async (req, res) => {
    for await (const _chunk of req) {}
    res.writeHead(400, { 'content-type': 'application/json' }).end(JSON.stringify({
      error: { code: 400, message: `API key not valid: ${secret}`, status: 'INVALID_ARGUMENT' },
    }));
  });
  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;

  clearModelEnv();
  t.after(async () => {
    globalThis.fetch = originalFetch;
    restoreEnv(before);
    server.closeAllConnections();
    await new Promise(resolveClose => server.close(resolveClose));
  });

  await assert.rejects(() => new PiSession({ auth: 'gemini' }).open(), /GEMINI_API_KEY/);

  process.env.GEMINI_API_KEY = secret;
  process.env.GEMINI_BASE_URL = `${base}/v1beta`;
  globalThis.fetch = (url, options) => {
    assert.equal(new URL(typeof url === 'string' ? url : url.url ?? url).origin, base);
    return originalFetch(url, options);
  };

  const session = new PiSession({ auth: 'gemini' });
  t.after(() => session.close());
  const done = new Promise((resolveDone, reject) => {
    session.on('disconnected', reject);
    session.on('message', message => { if (message.method === 'turn/completed') resolveDone(message.params.turn); });
  });
  await session.open();
  const { thread } = await session.request('thread/start', { developerInstructions: 'Test error redaction.', dynamicTools: [] });
  await session.request('turn/start', { threadId: thread.id, effort: 'low', input: [{ type: 'text', text: 'Ping.' }] });
  const turn = await done;
  assert.equal(turn.status, 'failed');
  assert.match(turn.error.message, /\[redacted\]/);
  assert.ok(!turn.error.message.includes(secret));
});

test('Gemini works end-to-end with verifyResult and answerCurrentScreen', { timeout: 20000 }, async t => {
  const before = { ...process.env };
  const originalFetch = globalThis.fetch;
  const secret = 'AIzaSyFakeVerifierKey';
  const requests = [];

  const server = http.createServer(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    requests.push(body);
    assert.equal(req.headers['x-goog-api-key'], secret);

    const hasVerifyTool = body.tools?.[0]?.functionDeclarations?.some(fn => fn.name === 'report_verification');
    if (hasVerifyTool) {
      const alreadyReported = body.contents.some(content => content.parts?.some(part => part.functionResponse?.name === 'report_verification'));
      writeGeminiSse(res, [{
        responseId: 'resp_verify',
        modelVersion: DEFAULT_GEMINI_MODEL,
        candidates: [{
          content: {
            role: 'model',
            parts: alreadyReported
              ? [{ text: 'Verified.' }]
              : [{ functionCall: { id: 'call_v1', name: 'report_verification', args: { verified: true, reason: 'Screenshot and element match.' } } }],
          },
          finishReason: 'STOP',
        }],
        usageMetadata: { promptTokenCount: 40, candidatesTokenCount: 10, totalTokenCount: 50 },
      }]);
      return;
    }

    assert.equal(body.tools, undefined, 'answerCurrentScreen must expose zero tools to Gemini');
    writeGeminiSse(res, [{
      responseId: 'resp_screen',
      modelVersion: DEFAULT_GEMINI_MODEL,
      candidates: [{
        content: { role: 'model', parts: [{ text: JSON.stringify({ complete: true, items: [{ ref: 'e2', field: 'label' }] }) }] },
        finishReason: 'STOP',
      }],
      usageMetadata: { promptTokenCount: 30, candidatesTokenCount: 12, totalTokenCount: 42 },
    }]);
  });

  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;
  clearModelEnv();
  process.env.GEMINI_API_KEY = secret;
  process.env.GEMINI_BASE_URL = `${base}/v1beta`;
  globalThis.fetch = (url, options) => {
    assert.equal(new URL(typeof url === 'string' ? url : url.url ?? url).origin, base);
    return originalFetch(url, options);
  };
  t.after(async () => {
    globalThis.fetch = originalFetch;
    restoreEnv(before);
    server.closeAllConnections();
    await new Promise(resolveClose => server.close(resolveClose));
  });

  const config = modelConfig({ auth: 'gemini' });
  const verification = await verifyResult({
    prompt: 'Check Wi-Fi status.',
    success: true,
    summary: 'Wi-Fi is On.',
    details: [{ label: 'Wi-Fi', value: 'On' }],
    answer: { kind: 'field', items: [{ ref: 'e2', field: 'label' }] },
    trace: [{ tool: 'list_elements', args: {}, result: { elements: [{ ref: 'e2', label: 'Wi-Fi: On' }] }, error: false }],
    finalObservation: [
      { type: 'text', text: '{"elements":[{"ref":"e2","label":"Wi-Fi: On"}]}' },
      { type: 'image', mimeType: 'image/png', data: TINY_PNG.toString('base64') },
    ],
    modelConfig: config,
  });
  assert.equal(verification.status, 'verified');
  assert.ok(requests[0].contents[0].parts.some(part => part.inlineData?.mimeType === 'image/png'));

  const screenAnswer = await answerCurrentScreen({
    prompt: 'Read the Wi-Fi status.',
    observation: {
      source: 'accessibility',
      foreground: { name: 'Settings' },
      truncated: false,
      elements: [{ ref: 'e2', role: 'StaticText', label: 'Wi-Fi: On', visible: true }],
    },
    modelConfig: config,
  });
  assert.equal(screenAnswer.success, true);
  assert.equal(screenAnswer.summary, 'Wi-Fi: On');
});

test('poki CLI supports gemini help, login, and status without leaking API keys', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'poki-gemini-cli-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const secret = 'AIzaSyFakeCliSecretDoNotPrint';

  const helpResult = await runPoki(['--help']);
  assert.equal(helpResult.code, 0, helpResult.output);
  assert.match(helpResult.output, /gemini/);
  assert.match(helpResult.output, /GEMINI_API_KEY/);

  const loginOk = await runPoki(['login', '--auth', 'gemini'], { GEMINI_API_KEY: secret });
  assert.equal(loginOk.code, 0, loginOk.output);
  assert.match(loginOk.output, /Gemini API key is present/);
  assert.ok(!loginOk.output.includes(secret));

  const loginGoogleOk = await runPoki(['login', '--auth', 'gemini'], { GOOGLE_API_KEY: secret });
  assert.equal(loginGoogleOk.code, 0, loginGoogleOk.output);
  assert.ok(!loginGoogleOk.output.includes(secret));

  const loginMissing = await runPoki(['login', '--auth', 'gemini']);
  assert.notEqual(loginMissing.code, 0);
  assert.match(loginMissing.output, /GEMINI_API_KEY/);

  const statusReady = await runPoki(['status'], {
    POKI_MCP_STATE_DIR: join(dir, 'missing-mcp'),
    GEMINI_API_KEY: secret,
  });
  assert.equal(statusReady.code, 1); // MCP unavailable in isolated temp dir
  assert.match(statusReady.output, /Access: gemini \(configured\)/);
  assert.match(statusReady.output, new RegExp(`Model: ${DEFAULT_GEMINI_MODEL}`));
  assert.doesNotMatch(statusReady.output, /Service tier:/);
  assert.ok(!statusReady.output.includes(secret));

  const statusMissing = await runPoki(['status'], {
    POKI_MCP_STATE_DIR: join(dir, 'missing-mcp'),
    POKI_AGENT_AUTH: 'gemini',
  });
  assert.equal(statusMissing.code, 1);
  assert.match(statusMissing.output, /Access: gemini \(not configured; set GEMINI_API_KEY\)/);
});

test('Gemini supports custom model IDs and rejects fuzzy model mismatches', { timeout: 20000 }, async t => {
  const before = { ...process.env };
  const originalFetch = globalThis.fetch;
  const secret = 'AIzaSyFakeCustomModelKey';
  const requests = [];

  const server = http.createServer(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    requests.push({ url: req.url, body: JSON.parse(raw) });
    writeGeminiSse(res, [{
      responseId: 'resp_custom',
      modelVersion: 'gemini-4-hydrogen',
      candidates: [{ content: { role: 'model', parts: [{ text: 'CUSTOM_OK' }] }, finishReason: 'STOP' }],
      usageMetadata: { promptTokenCount: 20, candidatesTokenCount: 4, totalTokenCount: 24 },
    }]);
  });
  server.listen(0, '127.0.0.1'); await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;
  clearModelEnv();
  process.env.GEMINI_API_KEY = secret;
  process.env.GEMINI_BASE_URL = `${base}/v1beta`;
  globalThis.fetch = (url, options) => {
    assert.equal(new URL(typeof url === 'string' ? url : url.url ?? url).origin, base);
    return originalFetch(url, options);
  };
  t.after(async () => {
    globalThis.fetch = originalFetch;
    restoreEnv(before);
    server.closeAllConnections();
    await new Promise(resolveClose => server.close(resolveClose));
  });

  // Model outside pi-ai's static catalog resolves via fallback with exact ID and low thinking.
  const session = new PiSession({ auth: 'gemini', model: 'gemini-4-hydrogen' });
  t.after(() => session.close());
  const texts = [];
  const done = new Promise((resolveDone, reject) => {
    session.on('disconnected', reject);
    session.on('message', message => {
      if (message.method === 'item/completed') texts.push(message.params.item.text);
      if (message.method === 'turn/completed') resolveDone(message.params.turn);
    });
  });
  await session.open();
  const { thread } = await session.request('thread/start', { developerInstructions: 'Reply CUSTOM_OK.', dynamicTools: [] });
  await session.request('turn/start', { threadId: thread.id, effort: 'low', input: [{ type: 'text', text: 'Ping.' }] });
  const turn = await done;
  assert.equal(turn.status, 'completed', turn.error?.message);
  assert.deepEqual(texts, ['CUSTOM_OK']);
  assert.equal(requests[0].url, '/v1beta/models/gemini-4-hydrogen:streamGenerateContent?alt=sse');
  assert.equal(requests[0].body.generationConfig?.thinkingConfig?.thinkingLevel, 'LOW');

  // Prefix matching another catalog model must not silently switch models.
  const mismatch = new PiSession({ auth: 'gemini', model: 'gemini-3.1-pro' });
  t.after(() => mismatch.close());
  await mismatch.open();
  await assert.rejects(
    () => mismatch.request('thread/start', { developerInstructions: 'Test mismatch.', dynamicTools: [] }),
    /pi resolved a different model/
  );
});

test('PhoneTask completes a full tool + screenshot + verification loop on Gemini', { timeout: 20000 }, async t => {
  const dir = await mkdtemp(join(tmpdir(), 'poki-gemini-task-'));
  const before = { ...process.env };
  const originalFetch = globalThis.fetch;
  const secret = 'AIzaSyFakePhoneTaskSecret';
  const modelRequests = [], deviceCalls = [];

  const geminiServer = http.createServer(async (req, res) => {
    let raw = ''; for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    modelRequests.push({ url: req.url, headers: req.headers, body });
    assert.equal(req.headers['x-goog-api-key'], secret);

    const toolNames = body.tools?.[0]?.functionDeclarations?.map(fn => fn.name) ?? [];
    if (toolNames.includes('report_verification')) {
      const doneVerify = body.contents.some(c => c.parts?.some(p => p.functionResponse?.name === 'report_verification'));
      writeGeminiSse(res, [{
        responseId: 'resp_task_verify',
        modelVersion: DEFAULT_GEMINI_MODEL,
        candidates: [{
          content: {
            role: 'model',
            parts: doneVerify
              ? [{ text: 'Verified.' }]
              : [{ functionCall: { id: 'call_verify', name: 'report_verification', args: { verified: true, reason: 'Screenshot and screen state confirm Gemini fixture ready.' } } }],
          },
          finishReason: 'STOP',
        }],
        usageMetadata: { promptTokenCount: 80, candidatesTokenCount: 15, totalTokenCount: 95 },
      }]);
      return;
    }

    const called = body.contents.flatMap(c => c.parts ?? []).filter(p => p.functionCall).map(p => p.functionCall.name);
    const nextCalls = [
      { id: 'c1', name: 'report_plan', args: { title: 'Check fixture', steps: ['Inspect screen'], currentStep: 1 } },
      { id: 'c2', name: 'launch_app', args: { bundle_id: 'org.example.gemini-fixture' } },
      { id: 'c3', name: 'take_screenshot', args: {} },
      { id: 'c4', name: 'finish_task', args: { success: true, summary: 'Gemini fixture ready.', details: [{ label: 'Status', value: 'Gemini fixture ready.' }], answer: { kind: 'field', items: [{ ref: 'e1', field: 'label' }] } } },
    ];
    const next = nextCalls[called.length];
    writeGeminiSse(res, [{
      responseId: `resp_task_${called.length + 1}`,
      modelVersion: DEFAULT_GEMINI_MODEL,
      candidates: [{
        content: {
          role: 'model',
          parts: next ? [{ functionCall: next }] : [{ text: 'Gemini fixture ready.' }],
        },
        finishReason: 'STOP',
      }],
      usageMetadata: { promptTokenCount: 100, candidatesTokenCount: 20, totalTokenCount: 120 },
    }]);
  });
  geminiServer.listen(0, '127.0.0.1'); await once(geminiServer, 'listening');
  const geminiOrigin = `http://127.0.0.1:${geminiServer.address().port}`;

  const activeMcp = new Set();
  const mcpServer = http.createServer(async (req, res) => {
    if (req.headers.authorization !== 'Bearer local-gemini-mcp') { res.writeHead(401).end(); return; }
    if (req.url === '/session/close' || req.url === '/request/cancel') { res.end('{}'); return; }
    if (req.url !== '/mcp') { res.writeHead(404).end(); return; }
    const dispatch = async (name, args) => {
      deviceCalls.push({ name, args });
      if (name === 'poki_mcp_status') return { content: [{ type: 'text', text: JSON.stringify({ connected: 1, selected: 'sim-gemini' }) }] };
      if (name === 'get_foreground_app') return { content: [{ type: 'text', text: JSON.stringify({ bundle_id: 'com.apple.springboard', name: 'SpringBoard' }) }] };
      if (name === 'launch_app') return { content: [{ type: 'text', text: JSON.stringify({ launched: true, foreground_verified: true, bundle_id: args.bundle_id, name: 'Gemini fixture' }) }] };
      if (name === 'list_elements') return { content: [{ type: 'text', text: JSON.stringify({ foreground: { bundle_id: 'org.example.gemini-fixture', name: 'Gemini fixture' }, elements: [{ ref: 'e1', label: 'Gemini fixture ready.', value: 'Gemini fixture ready.', role: 'StaticText', visible: true }] }) }] };
      if (name === 'take_screenshot') {
        return {
          content: [
            { type: 'text', text: JSON.stringify({ foreground: { bundle_id: 'org.example.gemini-fixture', name: 'Gemini fixture' }, elements: [{ ref: 'e1', label: 'Gemini fixture ready.', value: 'Gemini fixture ready.', role: 'StaticText', visible: true }] }) },
            { type: 'image', mimeType: 'image/png', data: TINY_PNG.toString('base64') },
          ],
        };
      }
      throw new Error(`Unexpected device call: ${name}`);
    };
    const server = createServer(dispatch);
    const transport = new NodeStreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
    activeMcp.add(server);
    res.once('close', () => { activeMcp.delete(server); void server.close(); });
    await server.connect(transport);
    await transport.handleRequest(req, res);
  });
  mcpServer.listen(0, '127.0.0.1'); await once(mcpServer, 'listening');
  const mcpOrigin = `http://127.0.0.1:${mcpServer.address().port}`;
  await writeFile(join(dir, 'mcp.json'), JSON.stringify({ url: `${mcpOrigin}/mcp`, token: 'local-gemini-mcp', enabled: true }), { mode: 0o600 });

  clearModelEnv();
  process.env.IDEVICE_TOOLS = process.execPath;
  process.env.POKI_MCP_STATE_DIR = dir;
  process.env.GEMINI_API_KEY = secret;
  process.env.GEMINI_BASE_URL = `${geminiOrigin}/v1beta`;
  globalThis.fetch = (url, options) => {
    const origin = new URL(typeof url === 'string' ? url : url.url ?? url).origin;
    assert.ok(origin === geminiOrigin || origin === mcpOrigin, `Unexpected network origin: ${origin}`);
    return originalFetch(url, options);
  };

  const task = new PhoneTask('Read the Gemini fixture status.', 'sim-gemini', {
    stateDirectory: join(dir, 'state'),
    stepTimeout: 15,
  });
  t.after(async () => {
    await task.close();
    await Promise.allSettled([...activeMcp].map(s => s.close()));
    globalThis.fetch = originalFetch;
    restoreEnv(before);
    geminiServer.closeAllConnections();
    mcpServer.closeAllConnections();
    await Promise.all([
      new Promise(r => geminiServer.close(r)),
      new Promise(r => mcpServer.close(r)),
    ]);
    await rm(dir, { recursive: true, force: true });
  });

  const closed = once(task, 'closed');
  void task.start();
  await closed;

  assert.equal(task.snapshot.phase, 'completed', task.snapshot.result);
  assert.equal(task.snapshot.result, 'Gemini fixture ready.');
  assert.equal(task.snapshot.execution.verification?.status, 'verified');
  assert.equal(task.modelConfig.auth, 'gemini');
  assert.equal(task.modelConfig.model, DEFAULT_GEMINI_MODEL);
  assert.ok(deviceCalls.some(call => call.name === 'take_screenshot'));
  assert.ok(modelRequests.some(req => req.body.tools?.[0]?.functionDeclarations?.some(fn => fn.name === 'report_verification')));
  assert.ok(modelRequests.some(req => JSON.stringify(req.body.contents).includes(TINY_PNG.toString('base64'))), 'Screenshot must reach Gemini in the PhoneTask loop');
  assert.ok(!JSON.stringify(task.snapshot).includes(secret), 'Gemini API key must never appear in task snapshots');
});
