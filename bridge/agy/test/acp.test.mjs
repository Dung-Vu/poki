import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, describe, it } from "node:test";
import {
  buildTextTranscript,
  createTextStreamFilter,
  parseChatCompletionRequest,
  parseTextCompletion,
} from "../lib/protocol.mjs";
import { createBridgeServer } from "../server.mjs";

const TOKEN = "test-bridge-token-0123456789abcdef";
const LOGGER = { info() {}, error() {} };
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const TOOLS = [{ type: "function", function: { name: "tap", parameters: { type: "object" } } }];
const BLOCK = '<tool_calls>\n[{"name":"tap","arguments":{"x":1}}]\n</tool_calls>';

// Speaks the part of ACP the bridge uses, and logs what it receives next to itself.
const STUB = `#!/usr/bin/env node
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
const root = dirname(fileURLToPath(import.meta.url));
const log = (entry) => appendFileSync(join(root, "log.ndjson"), JSON.stringify(entry) + "\\n");
const send = (message) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\\n");
log({ start: process.argv.slice(2), cwd: process.cwd() });
let count = 0;
const prompts = {};
const waiting = {};
createInterface({ input: process.stdin }).on("line", async (line) => {
  const { id, method, params, result } = JSON.parse(line);
  log({ method, params, result });
  if (method === "initialize") return send({ id, result: { protocolVersion: 1 } });
  if (method === "session/new") return send({ id, result: { sessionId: process.pid + "-" + ++count } });
  if (method === "session/close") return send({ id, result: {} });
  if (method === "session/cancel") return send({ id: waiting[params.sessionId], result: { stopReason: "cancelled" } });
  if (method === "session/set_model") {
    return send(params.modelId === "refused" ? { id, error: { code: -32602, message: "Unknown model ID" } } : { id, result: {} });
  }
  if (method !== "session/prompt") return;
  const { sessionId } = params;
  const text = params.prompt[0].text;
  const turn = (prompts[sessionId] = (prompts[sessionId] ?? 0) + 1);
  const say = (chunk) => send({ method: "session/update", params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: chunk } } } });
  const end = () => send({ id, result: { stopReason: "end_turn", usage: { inputTokens: 10, outputTokens: 5, thoughtTokens: 2, cachedReadTokens: 3 } } });
  if (text.includes("HANG")) { waiting[sessionId] = id; return; }
  if (text.includes("CRASH_ONCE") && !existsSync(join(root, "crashed"))) {
    writeFileSync(join(root, "crashed"), "");
    process.exit(3);
  }
  if (text.includes("BROKEN") && turn === 1) { say("On it. <tool_calls>[{oops]</tool_calls>"); return end(); }
  if (turn === 2) { say(${JSON.stringify(BLOCK)}); return end(); }
  if (text.includes("PERMISSION")) send({ id: 900, method: "session/request_permission", params: { sessionId } });
  say("Hello ");
  say("there.\\n\\n<tool");
  await new Promise((r) => setTimeout(r, 150));
  if (text.includes("AVAILABLE TOOLS")) say(${JSON.stringify(BLOCK.slice(5))});
  else say(" tag");
  end();
});
`;

let root;
let bridge;
let url;

const readLog = () =>
  readFileSync(join(root, "log.ndjson"), "utf8").trim().split("\n").map((line) => JSON.parse(line));

function post(body, init = {}) {
  return fetch(`${url}/v1/chat/completions`, {
    method: "POST",
    headers: { Authorization: `Bearer ${TOKEN}`, "Content-Type": "application/json" },
    body: JSON.stringify({ model: "gemini-helium-medium", ...body }),
    ...init,
  });
}

const user = (content) => ({ messages: [{ role: "user", content }] });

describe("persistent agy engine", () => {
  before(async () => {
    root = mkdtempSync(join(tmpdir(), "poki-acp-test-"));
    const agyBin = join(root, "agy.mjs");
    writeFileSync(agyBin, STUB);
    chmodSync(agyBin, 0o755);
    // A home left by a bridge that was killed (no process has this id).
    mkdirSync(join(root, "work", "acp-99999999-11111111-1111-1111-1111-111111111111"), { recursive: true });
    bridge = createBridgeServer({ token: TOKEN, agyBin, workdir: join(root, "work"), logger: LOGGER });
    ({ url } = await bridge.listen(0, "127.0.0.1"));
  });

  after(async () => {
    await bridge.close();
    const left = readdirSync(join(root, "work"));
    rmSync(root, { recursive: true, force: true });
    assert.deepEqual(left, [], "every private home is removed");
  });

  it("streams text while the model writes and sends the tool call without its block", async () => {
    const res = await post({ ...user("Tap it"), tools: TOOLS, stream: true, stream_options: { include_usage: true } });
    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let body = "";
    while (!body.includes("there.")) body += decoder.decode((await reader.read()).value, { stream: true });
    assert.ok(!body.includes("[DONE]"), "text arrives before the turn ends");
    for (let part = await reader.read(); !part.done; part = await reader.read()) body += decoder.decode(part.value);

    const frames = body.split("\n\n").filter((b) => b.startsWith("data: {")).map((b) => JSON.parse(b.slice(6)));
    const deltas = frames.flatMap((f) => f.choices.map((c) => c.delta));
    assert.equal(deltas.map((d) => d.content ?? "").join(""), "Hello there.");
    assert.equal(deltas.filter((d) => d.role).length, 1);
    assert.equal(new Set(frames.map((f) => f.id)).size, 1);
    const [call] = deltas.flatMap((d) => d.tool_calls ?? []);
    assert.deepEqual([call.function.name, call.function.arguments], ["tap", '{"x":1}']);
    assert.equal(frames.at(-2).choices[0].finish_reason, "tool_calls");
    assert.equal(frames.at(-1).usage.prompt_tokens, 13);
    assert.ok(body.trimEnd().endsWith("data: [DONE]"));
  });

  it("sends images inline, and keeps agy apart from the owner's own configuration", async () => {
    const image = { type: "image_url", image_url: { url: `data:image/png;base64,${PNG}` } };
    const res = await post(user([{ type: "text", text: "See PERMISSION" }, image]));
    assert.equal((await res.json()).choices[0].message.content, "Hello there.\n\n<tool tag");

    const log = readLog();
    const prompt = log.findLast((e) => e.method === "session/prompt").params.prompt;
    assert.deepEqual(prompt.at(-1), { type: "image", mimeType: "image/png", data: PNG });
    const { start, cwd } = log.find((e) => e.start);
    assert.ok(start[start.indexOf("--gemini-dir") + 1].includes(join("work", "acp-")));
    assert.ok(start.includes("--include-default-customizations=false"));
    assert.match(cwd, /work\/acp-/);
    assert.deepEqual(log.find((e) => e.result?.outcome).result, { outcome: { outcome: "cancelled" } });
  });

  it("reuses one process, with a new session for every request", async () => {
    await Promise.all([post(user("a")), post(user("b")), post(user("c"))]);
    const log = readLog();
    assert.equal(log.filter((e) => e.start).length, 1);
    const sessions = log.filter((e) => e.method === "session/prompt").map((e) => e.params.sessionId);
    assert.equal(new Set(sessions).size, sessions.length);
  });

  it("asks once for a corrected block when the tool call is malformed", async () => {
    const res = await post({ ...user("BROKEN"), tools: TOOLS });
    const { message } = (await res.json()).choices[0];
    assert.equal(message.content, "On it.");
    assert.equal(message.tool_calls[0].function.name, "tap");
  });

  it("retries on a new process after a crash", async () => {
    const res = await post(user("CRASH_ONCE"));
    assert.equal(res.status, 200);
    assert.equal(readLog().filter((e) => e.start).length, 2);
  });

  it("never prompts after agy refuses the model", async () => {
    const before = readLog().filter((e) => e.method === "session/prompt").length;
    const res = await post({ ...user("Hi"), model: "refused" });
    assert.equal(res.status, 502);
    assert.match((await res.json()).error.message, /Unknown model ID/);
    assert.equal(readLog().filter((e) => e.method === "session/prompt").length, before);
  });

  it("cancels the turn when the client goes away", async () => {
    const abort = new AbortController();
    const pending = post(user("HANG"), { signal: abort.signal });
    const until = async (check) => {
      for (let i = 0; i < 100 && !check(); i += 1) await new Promise((r) => setTimeout(r, 20));
      assert.ok(check());
    };
    await until(() => readLog().some((e) => e.params?.prompt?.[0].text.includes("HANG")));
    abort.abort();
    await assert.rejects(pending);
    await until(() => readLog().some((e) => e.method === "session/cancel"));
  });
});

describe("text tool protocol", () => {
  const request = parseChatCompletionRequest({
    model: "m",
    tools: TOOLS,
    messages: [
      { role: "user", content: "Tap" },
      { role: "assistant", tool_calls: [{ id: "c1", function: { name: "tap", arguments: '{"x":1}' } }] },
      { role: "tool", tool_call_id: "c1", content: "ok" },
    ],
  });

  it("writes earlier calls in the form the model has to answer in", () => {
    const transcript = buildTextTranscript(request);
    assert.ok(transcript.includes(`[ASSISTANT]\n${BLOCK}`));
    assert.ok(!transcript.includes("arguments_json"));
  });

  it("never shows a part of the block, however the text is cut", () => {
    for (const [raw, shown] of [
      [`Done.\n\n${BLOCK}`, "Done."],
      [`Done.\n\`\`\`json\n${BLOCK}\n\`\`\``, "Done."],
      [BLOCK, ""],
      ["1 < 2 and <b>bold</b>", "1 < 2 and <b>bold</b>"],
    ]) {
      const filter = createTextStreamFilter(request);
      let seen = "";
      for (let i = 1; i <= raw.length; i += 1) {
        seen += filter(raw.slice(0, i));
        assert.ok(shown.startsWith(seen), `showed ${JSON.stringify(seen)}`);
      }
      const parsed = parseTextCompletion(raw, request);
      assert.equal(parsed.content ?? "", shown);
      assert.equal(parsed.toolCalls.length, raw.includes(BLOCK) ? 1 : 0);
    }
  });

  it("rejects undeclared tools and arguments that are not an object", () => {
    for (const calls of ['[{"name":"rm","arguments":{}}]', '[{"name":"tap","arguments":[1]}]', "{"]) {
      assert.throws(() => parseTextCompletion(`<tool_calls>${calls}</tool_calls>`, request), {
        code: "bad_tool_calls",
      });
    }
  });
});
