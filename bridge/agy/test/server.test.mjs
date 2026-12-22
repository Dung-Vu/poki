import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, readdirSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";
import { cleanupStaleRequestDirs } from "../lib/runner.mjs";
import { createBridgeServer } from "../server.mjs";

const TEST_TOKEN = "test-bridge-token-0123456789abcdef";
const SILENT_LOGGER = { info() {}, error() {} };
const PNG_1X1_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const PNG_DATA_URL = `data:image/png;base64,${PNG_1X1_B64}`;
const WEBP_DATA_URL = `data:image/webp;base64,${Buffer.from("RIFF\x00\x00\x00\x00WEBP").toString("base64")}`;

function parseSseBody(text) {
  const events = [];
  let sawDone = false;
  for (const block of text.split("\n\n")) {
    const trimmed = block.trim();
    if (!trimmed || trimmed.startsWith(":")) continue; // SSE comments (keep-alive) carry no event
    assert.ok(trimmed.startsWith("data: "), `Expected SSE data line, got: ${trimmed}`);
    const payload = trimmed.slice(6);
    if (payload === "[DONE]") {
      sawDone = true;
    } else {
      events.push(JSON.parse(payload));
    }
  }
  return { events, sawDone };
}

describe("server.mjs HTTP contract", () => {
  it("rejects short tokens and invalid effort configuration", () => {
    assert.throws(() => createBridgeServer({ token: "too-short" }), /at least 16/);
    assert.throws(
      () =>
        createBridgeServer({
          token: TEST_TOKEN,
          effort: "ludicrous",
          enablePeriodicSweep: false,
          logger: SILENT_LOGGER,
        }),
      /Invalid AGY_EFFORT/,
    );
  });

  it("serves /health without auth, enforces Bearer auth, /v1/models, and /v1/responses 404", async () => {
    let modelFetchCount = 0;
    const bridge = createBridgeServer({
      token: TEST_TOKEN,
      enablePeriodicSweep: false,
      logger: SILENT_LOGGER,
      fetchModels: async () => {
        modelFetchCount += 1;
        return "gemini-4-hydrogen-low\tGemini Hydrogen (Low)\ngemini-4-carbon-low\tGemini Carbon (Low)\n";
      },
      runner: async () => ({
        stdout: JSON.stringify({ status: "SUCCESS", response: "OK.\n" }),
      }),
    });
    const { url } = await bridge.listen(0, "127.0.0.1");

    try {
      // Unauthenticated /health
      const healthRes = await fetch(`${url}/health`);
      assert.equal(healthRes.status, 200);
      const healthBody = await healthRes.json();
      assert.deepEqual(healthBody, { ok: true, service: "poki-agy-bridge" });
      assert.ok(!JSON.stringify(healthBody).includes(TEST_TOKEN));

      // Missing & wrong auth -> 401
      for (const route of [
        { method: "GET", path: "/v1/models" },
        { method: "POST", path: "/v1/responses" },
        { method: "POST", path: "/v1/chat/completions" },
      ]) {
        const unauth = await fetch(`${url}${route.path}`, { method: route.method });
        assert.equal(unauth.status, 401);
        const errBody = await unauth.json();
        assert.equal(errBody.error.type, "authentication_error");

        const wrongKey = await fetch(`${url}${route.path}`, {
          method: route.method,
          headers: { Authorization: "Bearer wrong-token-0123456789abcdef" },
        });
        assert.equal(wrongKey.status, 401);
      }

      // GET /v1/models with Bearer auth (and cached on 2nd call)
      const modelsRes1 = await fetch(`${url}/v1/models`, {
        headers: { Authorization: `Bearer ${TEST_TOKEN}` },
      });
      assert.equal(modelsRes1.status, 200);
      const modelsBody = await modelsRes1.json();
      assert.equal(modelsBody.object, "list");
      assert.deepEqual(
        modelsBody.data.map((m) => m.id),
        ["gemini-4-hydrogen-low", "gemini-4-carbon-low"],
      );

      const modelsRes2 = await fetch(`${url}/v1/models`, {
        headers: { Authorization: `Bearer ${TEST_TOKEN}` },
      });
      assert.equal(modelsRes2.status, 200);
      assert.equal(modelFetchCount, 1);

      // POST /v1/responses -> 404 (no "model" keyword so Poki Automatic switches to chat/completions)
      const responsesRes = await fetch(`${url}/v1/responses`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ model: "gemini-4-hydrogen-low", input: "Reply with OK." }),
      });
      assert.equal(responsesRes.status, 404);
      const responsesErr = await responsesRes.json();
      assert.equal(
        responsesErr.error.message,
        "Responses API is not supported; use /v1/chat/completions.",
      );
      assert.equal(responsesErr.error.type, "invalid_request_error");
      assert.ok(!responsesErr.error.message.toLowerCase().includes("model"));

      // Unknown route -> 404, wrong method -> 405
      const unknownRes = await fetch(`${url}/v1/unknown`, {
        headers: { Authorization: `Bearer ${TEST_TOKEN}` },
      });
      assert.equal(unknownRes.status, 404);
      const wrongMethod = await fetch(`${url}/v1/chat/completions`, {
        method: "GET",
        headers: { Authorization: `Bearer ${TEST_TOKEN}` },
      });
      assert.equal(wrongMethod.status, 405);
    } finally {
      await bridge.close();
    }
  });

  it("handles non-streaming and SSE streaming chat, tool calls, multimodal tool turns, and usage", async () => {
    const receivedRequests = [];
    const bridge = createBridgeServer({
      token: TEST_TOKEN,
      enablePeriodicSweep: false,
      logger: SILENT_LOGGER,
      runner: async (req) => {
        receivedRequests.push(req);
        if (req.useToolSchema) {
          return {
            stdout: JSON.stringify({
              status: "SUCCESS",
              structured_output: {
                assistant_text: "Opening Wi-Fi settings.",
                tool_calls: [{ name: "tap", arguments_json: '{"x":180,"y":420}' }],
              },
              usage: {
                input_tokens: 900,
                output_tokens: 55,
                thinking_tokens: 20,
                cache_read_tokens: 100,
                total_tokens: 955,
              },
            }),
          };
        }
        return {
          stdout: JSON.stringify({
            status: "SUCCESS",
            response: "OK.\n",
            usage: { input_tokens: 50, output_tokens: 5, thinking_tokens: 2, cache_read_tokens: 0, total_tokens: 55 },
          }),
        };
      },
    });
    const { url } = await bridge.listen(0, "127.0.0.1");

    try {
      // 1. Plain non-streaming ConnectionCheck
      const plainRes = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          messages: [{ role: "user", content: "Reply with OK." }],
        }),
      });
      assert.equal(plainRes.status, 200);
      const plainJson = await plainRes.json();
      assert.equal(plainJson.object, "chat.completion");
      assert.equal(plainJson.model, "gemini-4-hydrogen-low");
      assert.equal(plainJson.choices[0].message.role, "assistant");
      assert.equal(plainJson.choices[0].message.content, "OK.");
      assert.equal(plainJson.choices[0].finish_reason, "stop");
      assert.equal(plainJson.usage.prompt_tokens, 50);

      // 2. Streaming SSE with tools + multimodal user & tool images + include_usage
      const sseRes = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          stream: true,
          stream_options: { include_usage: true },
          messages: [
            { role: "system", content: "Control the phone." },
            {
              role: "user",
              content: [
                { type: "text", text: "Open Wi-Fi" },
                { type: "image_url", image_url: { url: PNG_DATA_URL } },
              ],
            },
            {
              role: "assistant",
              content: null,
              tool_calls: [{ id: "call_1", type: "function", function: { name: "screenshot", arguments: "{}" } }],
            },
            {
              role: "tool",
              tool_call_id: "call_1",
              name: "screenshot",
              content: [
                { type: "text", text: "Screen captured." },
                { type: "image_url", image_url: { url: WEBP_DATA_URL } },
              ],
            },
          ],
          tools: [
            { type: "function", function: { name: "tap", parameters: { type: "object" } } },
            { type: "function", function: { name: "screenshot", parameters: { type: "object" } } },
          ],
          tool_choice: { type: "function", function: { name: "tap" } },
        }),
      });
      assert.equal(sseRes.status, 200);
      assert.match(sseRes.headers.get("content-type") ?? "", /^text\/event-stream/i);
      const { events, sawDone } = parseSseBody(await sseRes.text());
      assert.equal(sawDone, true);
      assert.equal(events.length, 5);
      assert.deepEqual(events[0].choices[0].delta, { role: "assistant" });
      assert.deepEqual(events[1].choices[0].delta, { content: "Opening Wi-Fi settings." });
      const tcDelta = events[2].choices[0].delta.tool_calls[0];
      assert.equal(tcDelta.index, 0);
      assert.match(tcDelta.id, /^call_[A-Za-z0-9]+$/);
      assert.equal(tcDelta.type, "function");
      assert.equal(tcDelta.function.name, "tap");
      assert.equal(tcDelta.function.arguments, '{"x":180,"y":420}');
      assert.equal(events[3].choices[0].finish_reason, "tool_calls");
      assert.deepEqual(events[4].choices, []);
      assert.equal(events[4].usage.prompt_tokens, 900);
      assert.equal(events[4].usage.prompt_tokens_details.cached_tokens, 100);
      assert.equal(events[4].usage.completion_tokens_details.reasoning_tokens, 20);
      assert.equal(receivedRequests[1].images.length, 2);

      // 3. Streaming SSE WITHOUT include_usage omits final usage chunk
      const sseNoUsage = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          stream: true,
          messages: [{ role: "user", content: "Reply with OK." }],
          tools: [{ type: "function", function: { name: "tap" } }],
          tool_choice: "none",
        }),
      });
      assert.equal(sseNoUsage.status, 200);
      const parsedNoUsage = parseSseBody(await sseNoUsage.text());
      assert.equal(parsedNoUsage.sawDone, true);
      assert.equal(parsedNoUsage.events.some((ev) => ev.usage !== undefined), false);
      assert.equal(parsedNoUsage.events.at(-1).choices[0].finish_reason, "stop");
    } finally {
      await bridge.close();
    }
  });

  it("returns 400, 413, and 502 error shapes and redacts bearer tokens from upstream errors", async () => {
    let mode = "leak";
    const bridge = createBridgeServer({
      token: TEST_TOKEN,
      maxBodyBytes: 1024,
      enablePeriodicSweep: false,
      logger: SILENT_LOGGER,
      runner: async () => {
        if (mode === "leak") {
          throw new Error(
            `Upstream failure using Authorization: Bearer ${TEST_TOKEN} and ?key=secret999999`,
          );
        }
        return {
          stdout: JSON.stringify({
            status: "SUCCESS",
            structured_output: {
              assistant_text: "",
              tool_calls: [{ name: "undeclared_tool", arguments_json: "{}" }],
            },
          }),
        };
      },
    });
    const { url } = await bridge.listen(0, "127.0.0.1");

    try {
      // 400 malformed JSON
      const badJson = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: "{not-valid-json",
      });
      assert.equal(badJson.status, 400);
      assert.equal((await badJson.json()).error.type, "invalid_request_error");

      // 400 invalid model
      const badModel = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "../bad",
          messages: [{ role: "user", content: "Hi" }],
        }),
      });
      assert.equal(badModel.status, 400);

      // 413 payload too large (Content-Length check)
      const tooLarge = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          messages: [{ role: "user", content: "a".repeat(2048) }],
        }),
      });
      assert.equal(tooLarge.status, 413);
      assert.equal((await tooLarge.json()).error.type, "invalid_request_error");

      // 413 payload too large (streaming body without Content-Length)
      const streamedPayload = JSON.stringify({
        model: "gemini-4-hydrogen-low",
        messages: [{ role: "user", content: "b".repeat(2048) }],
      });
      const streamBody = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(streamedPayload.slice(0, 512)));
          controller.enqueue(new TextEncoder().encode(streamedPayload.slice(512)));
          controller.close();
        },
      });
      const tooLargeChunked = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        duplex: "half",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: streamBody,
      });
      assert.equal(tooLargeChunked.status, 413);
      assert.equal((await tooLargeChunked.json()).error.type, "invalid_request_error");

      // 502 upstream error with secret redaction
      const leakRes = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          messages: [{ role: "user", content: "Hi" }],
        }),
      });
      assert.equal(leakRes.status, 502);
      const leakBody = await leakRes.json();
      assert.equal(leakBody.error.type, "upstream_error");
      assert.ok(!leakBody.error.message.includes(TEST_TOKEN));
      assert.ok(!leakBody.error.message.includes("secret999999"));
      assert.match(leakBody.error.message, /\[redacted\]/);

      // 502 invalid/undeclared tool returned by model
      mode = "bad-tool";
      const badToolRes = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          stream: true,
          messages: [{ role: "user", content: "Act" }],
          tools: [{ type: "function", function: { name: "tap" } }],
        }),
      });
      // A streaming request already answered 200 with keep-alive comments, so the failure arrives as
      // an OpenAI-style error event in the stream.
      assert.equal(badToolRes.status, 200);
      const badToolText = await badToolRes.text();
      const errorLine = badToolText.split("\n\n").find((block) => block.startsWith("data: "));
      const badToolBody = JSON.parse(errorLine.slice(6));
      assert.equal(badToolBody.error.code, 502);
      assert.match(badToolBody.error.message, /undeclared tool/);
    } finally {
      await bridge.close();
    }
  });

  it("keeps a slow streaming request alive with SSE comments before the answer", async () => {
    let finish;
    const bridge = createBridgeServer({
      token: TEST_TOKEN,
      enablePeriodicSweep: false,
      keepAliveMs: 20,
      logger: SILENT_LOGGER,
      fetchModels: async () => "gemini-4-hydrogen-low\tGemini Hydrogen (Low)\n",
      runner: () =>
        new Promise((resolveRun) => {
          finish = () => resolveRun({ stdout: JSON.stringify({ status: "SUCCESS", response: "Done.\n" }) });
        }),
    });
    const { url } = await bridge.listen(0, "127.0.0.1");
    try {
      const res = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: { Authorization: `Bearer ${TEST_TOKEN}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          stream: true,
          messages: [{ role: "user", content: "Hi" }],
        }),
      });
      // Headers arrive while the runner is still working.
      assert.equal(res.status, 200);
      assert.match(res.headers.get("content-type"), /text\/event-stream/);
      const reader = res.body.getReader();
      const decoder = new TextDecoder();
      let early = "";
      while ((early.match(/: keep-alive/g) ?? []).length < 2) {
        const { value } = await reader.read();
        early += decoder.decode(value, { stream: true });
      }
      assert.ok(!early.includes("data: "), "no event before the runner finishes");
      finish();
      let rest = "";
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        rest += decoder.decode(value, { stream: true });
      }
      const { sawDone } = parseSseBody(early + rest);
      assert.ok(sawDone);
    } finally {
      await bridge.close();
    }
  });

  it("enforces AGY_BRIDGE_CONCURRENCY limit across parallel HTTP requests", async () => {
    let active = 0;
    let peak = 0;
    const bridge = createBridgeServer({
      token: TEST_TOKEN,
      concurrency: 2,
      enablePeriodicSweep: false,
      logger: SILENT_LOGGER,
      runner: async () => {
        active += 1;
        peak = Math.max(peak, active);
        await new Promise((r) => setTimeout(r, 35));
        active -= 1;
        return { stdout: JSON.stringify({ status: "SUCCESS", response: "OK\n" }) };
      },
    });
    const { url } = await bridge.listen(0, "127.0.0.1");

    try {
      const responses = await Promise.all(
        Array.from({ length: 5 }, (_, idx) =>
          fetch(`${url}/v1/chat/completions`, {
            method: "POST",
            headers: {
              Authorization: `Bearer ${TEST_TOKEN}`,
              "Content-Type": "application/json",
            },
            body: JSON.stringify({
              model: "gemini-4-hydrogen-low",
              messages: [{ role: "user", content: `Ping ${idx}` }],
            }),
          }),
        ),
      );
      for (const res of responses) {
        assert.equal(res.status, 200);
      }
      assert.equal(peak, 2);
    } finally {
      await bridge.close();
    }
  });

  it("spawns stub agy in isolated per-request subdirs, cleans up on success/failure, and sweeps stale dirs", async () => {
    const sandboxRoot = mkdtempSync(join(tmpdir(), "poki-agy-test-"));
    const workdir = join(sandboxRoot, "work");
    const stubBin = join(sandboxRoot, "stub-agy.mjs");

    // Pre-populate stale and fresh bridge dirs plus an unrelated folder to verify sweep rules.
    mkdirSync(workdir, { recursive: true });
    const staleDir = join(workdir, "req-11111111-1111-1111-1111-111111111111");
    const freshDir = join(workdir, "req-22222222-2222-2222-2222-222222222222");
    const unrelatedDir = join(workdir, "keep-me");
    mkdirSync(staleDir);
    mkdirSync(freshDir);
    mkdirSync(unrelatedDir);
    const twoHoursAgo = new Date(Date.now() - 2 * 60 * 60 * 1000);
    utimesSync(staleDir, twoHoursAgo, twoHoursAgo);

    // Executable Node stub pretending to be `agy`.
    writeFileSync(
      stubBin,
      `#!/usr/bin/env node
import { existsSync, readFileSync } from "node:fs";
import { basename } from "node:path";

const args = process.argv.slice(2);
if (args[0] === "models") {
  process.stdout.write("gemini-4-hydrogen-low\\tGemini Hydrogen (Low)\\n");
  process.exit(0);
}

const cwd = process.cwd();
const dirName = basename(cwd);
const hasTranscript = existsSync("transcript.txt");
const hasImage1 = existsSync("image-1.png");
const hasImage2 = existsSync("image-2.webp");
const schemaIdx = args.indexOf("--json-schema");
const hasSchema = schemaIdx >= 0 && existsSync(args[schemaIdx + 1]);
const effortIdx = args.indexOf("--effort");
const effort = effortIdx >= 0 ? args[effortIdx + 1] : null;
const transcript = hasTranscript ? readFileSync("transcript.txt", "utf8") : "";

if (transcript.includes("TRIGGER_FAIL")) {
  process.stderr.write("stub failure with Bearer ${TEST_TOKEN}\\n");
  process.exit(1);
}

if (hasSchema) {
  process.stdout.write(JSON.stringify({
    status: "SUCCESS",
    structured_output: {
      assistant_text: JSON.stringify({ dirName, hasTranscript, hasImage1, hasImage2, hasSchema, effort }),
      tool_calls: [{ name: "tap", arguments_json: "{\\"x\\":7,\\"y\\":9}" }]
    },
    usage: { input_tokens: 111, output_tokens: 22, thinking_tokens: 5, cache_read_tokens: 10, total_tokens: 133 }
  }));
} else {
  process.stdout.write(JSON.stringify({
    status: "SUCCESS",
    response: "STUB_OK\\n",
    usage: { input_tokens: 10, output_tokens: 2, thinking_tokens: 0, cache_read_tokens: 0, total_tokens: 12 }
  }));
}
`,
      { encoding: "utf8" },
    );
    chmodSync(stubBin, 0o755);

    const bridge = createBridgeServer({
      token: TEST_TOKEN,
      agyBin: stubBin,
      workdir,
      effort: "low",
      enablePeriodicSweep: false,
      logger: SILENT_LOGGER,
    });
    const { url } = await bridge.listen(0, "127.0.0.1");

    try {
      // Startup sweep should have removed staleDir only.
      const afterStart = readdirSync(workdir).sort();
      assert.deepEqual(afterStart, ["keep-me", "req-22222222-2222-2222-2222-222222222222"]);

      // Success request with images + tools -> verifies isolated files & args + cleanup
      const okRes = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          messages: [
            {
              role: "user",
              content: [
                { type: "text", text: "Tap target" },
                { type: "image_url", image_url: { url: PNG_DATA_URL } },
              ],
            },
            {
              role: "tool",
              tool_call_id: "call_prev",
              content: [{ type: "image_url", image_url: { url: WEBP_DATA_URL } }],
            },
          ],
          tools: [{ type: "function", function: { name: "tap" } }],
        }),
      });
      assert.equal(okRes.status, 200);
      const okJson = await okRes.json();
      const meta = JSON.parse(okJson.choices[0].message.content);
      assert.match(meta.dirName, /^req-[0-9a-f-]+$/);
      assert.equal(meta.hasTranscript, true);
      assert.equal(meta.hasImage1, true);
      assert.equal(meta.hasImage2, true);
      assert.equal(meta.hasSchema, true);
      assert.equal(meta.effort, "low");
      assert.equal(okJson.choices[0].message.tool_calls[0].function.name, "tap");

      // Failed request -> verifies secret redaction AND temp subdir cleanup in finally
      const failRes = await fetch(`${url}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${TEST_TOKEN}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: "gemini-4-hydrogen-low",
          messages: [{ role: "user", content: "TRIGGER_FAIL" }],
        }),
      });
      assert.equal(failRes.status, 502);
      const failJson = await failRes.json();
      assert.ok(!failJson.error.message.includes(TEST_TOKEN));
      assert.match(failJson.error.message, /\[redacted\]/);

      // Zero new req-* directories leaked after success or failure!
      assert.deepEqual(readdirSync(workdir).sort(), [
        "keep-me",
        "req-22222222-2222-2222-2222-222222222222",
      ]);

      // Manual stale cleanup with maxAgeMs=0 cleans remaining req-* dir but preserves unrelated folder.
      const removed = cleanupStaleRequestDirs(workdir, 0, () => Date.now() + 10_000);
      assert.equal(removed, 1);
      assert.deepEqual(readdirSync(workdir), ["keep-me"]);
    } finally {
      await bridge.close();
      rmSync(sandboxRoot, { recursive: true, force: true });
    }
  });
});
