import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  createModelRegistry,
  FALLBACK_MODELS,
  isValidModelId,
  parseAgyModelsOutput,
  stripAnsi,
  toOpenAIModelList,
} from "../lib/models.mjs";
import {
  BridgeRequestError,
  BridgeUpstreamError,
  buildAgyPrompt,
  buildToolCallSchema,
  createLimiter,
  formatSSEStream,
  isBridgeTempDirName,
  parseAgyOutput,
  parseChatCompletionRequest,
  redactSecrets,
  toChatCompletionResponse,
  toChatCompletionStreamFrames,
} from "../lib/protocol.mjs";

const PNG_1X1_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
const JPEG_DATA_URL = `data:image/jpeg;base64,${Buffer.from([0xff, 0xd8, 0xff, 0xd9]).toString("base64")}`;
const PNG_DATA_URL = `data:image/png;base64,${PNG_1X1_B64}`;
const WEBP_DATA_URL = `data:image/webp;base64,${Buffer.from("RIFF\x00\x00\x00\x00WEBP").toString("base64")}`;
const GIF_DATA_URL = `data:image/gif;base64,${Buffer.from("GIF89a").toString("base64")}`;

describe("models.mjs", () => {
  it("validates model IDs strictly", () => {
    assert.equal(isValidModelId("gemini-4-hydrogen-low"), true);
    assert.equal(isValidModelId("gemini-3.8-flash_preview"), true);
    assert.equal(isValidModelId("A"), true);
    assert.equal(isValidModelId(""), false);
    assert.equal(isValidModelId("google/gemini-4-hydrogen"), false);
    assert.equal(isValidModelId("../etc/passwd"), false);
    assert.equal(isValidModelId("-leading-dash"), false);
    assert.equal(isValidModelId("has space"), false);
    assert.equal(isValidModelId("a".repeat(82)), false);
  });

  it("strips ANSI escape sequences and spinner frames when parsing agy models", () => {
    const raw =
      "\x1b[2K\r⠋ Fetching available models...\x1b[2K\r⠙ Fetching available models...\r" +
      "gemini-4-hydrogen-low\tGemini Hydrogen (Low)\n" +
      "\x1b[32mgemini-4-carbon-low\x1b[0m   Gemini Carbon (Low)\n" +
      "gemini-4-hydrogen-low\tDuplicate Should Be Ignored\n" +
      "Fetching available models...\n" +
      "gemini-helium-low\n" +
      "Done\n";

    assert.equal(stripAnsi("\x1b[31mred\x1b[0m"), "red");
    const parsed = parseAgyModelsOutput(raw);
    assert.deepEqual(parsed, [
      { id: "gemini-4-hydrogen-low", name: "Gemini Hydrogen (Low)" },
      { id: "gemini-4-carbon-low", name: "Gemini Carbon (Low)" },
      { id: "gemini-helium-low", name: "gemini-helium-low" },
    ]);
  });

  it("caches live model lists within TTL, coalesces refreshes, and falls back safely", async () => {
    let clock = 1_000_000;
    let calls = 0;
    let shouldFail = false;

    const registry = createModelRegistry({
      ttlMs: 60_000,
      now: () => clock,
      fetchModels: async () => {
        calls += 1;
        await new Promise((r) => setTimeout(r, 10));
        if (shouldFail) throw new Error("agy unavailable");
        return "gemini-4-hydrogen-low\tGemini Hydrogen (Low)\ngemini-4-neon-low\tGemini Neon (Low)\n";
      },
    });

    // Coalesce concurrent initial calls.
    const [first, second] = await Promise.all([
      registry.listModels(),
      registry.listModels(),
    ]);
    assert.equal(calls, 1);
    assert.equal(first.source, "live");
    assert.equal(second.source, "live");
    assert.equal(first.models.length, 2);

    // Cached hit within TTL.
    clock += 30_000;
    const cached = await registry.listModels();
    assert.equal(calls, 1);
    assert.equal(cached.source, "cache");

    // Expired TTL + failure falls back to stale cache.
    clock += 40_000;
    shouldFail = true;
    const stale = await registry.listModels();
    assert.equal(calls, 2);
    assert.equal(stale.source, "stale-cache");
    assert.equal(stale.models[0].id, "gemini-4-hydrogen-low");

    // Fresh registry with failure returns FALLBACK_MODELS.
    const failingRegistry = createModelRegistry({
      fetchModels: async () => {
        throw new Error("boom");
      },
      now: () => 1_700_000_000_000,
    });
    const { payload, source } = await failingRegistry.getOpenAIModelList();
    assert.equal(source, "fallback");
    assert.equal(payload.object, "list");
    assert.equal(payload.data.length, FALLBACK_MODELS.length);
    assert.equal(payload.data[0].id, "gemini-4-hydrogen-low");
    assert.equal(payload.data[0].object, "model");
    assert.equal(payload.data[0].owned_by, "agy-bridge");
    assert.deepEqual(
      toOpenAIModelList([{ id: "gemini-4-hydrogen-low", name: "Hydrogen" }], { created: 123 }),
      {
        object: "list",
        data: [
          {
            id: "gemini-4-hydrogen-low",
            object: "model",
            created: 123,
            owned_by: "agy-bridge",
            name: "Hydrogen",
          },
        ],
      },
    );
  });
});

describe("protocol.mjs request parsing & prompt building", () => {
  it("parses plain chat without forcing JSON schema (ConnectionCheck friendly)", () => {
    const req = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [
        { role: "system", content: "Be concise." },
        { role: "developer", content: [{ type: "text", text: "Answer directly." }] },
        { role: "user", content: "Reply with OK." },
      ],
    });

    assert.equal(req.model, "gemini-4-hydrogen-low");
    assert.equal(req.stream, false);
    assert.equal(req.useToolSchema, false);
    assert.equal(req.jsonSchema, null);
    assert.equal(req.images.length, 0);
    assert.match(req.transcript, /=== SYSTEM INSTRUCTIONS ===/);
    assert.match(req.transcript, /Be concise\./);
    assert.match(req.transcript, /Answer directly\./);
    assert.match(req.transcript, /\[USER\]\nReply with OK\./);

    // Inline fast path for short text-only prompts.
    const inlinePrompt = buildAgyPrompt({
      transcript: req.transcript,
      imageFiles: [],
      useToolSchema: false,
    });
    assert.match(inlinePrompt, /Do NOT invoke any local tools/);
    assert.match(inlinePrompt, /Reply with OK\./);

    // File-reference path when transcript exceeds inline limit.
    const filePrompt = buildAgyPrompt({
      transcript: "x".repeat(9_000),
      transcriptFile: "transcript.txt",
      imageFiles: [],
      inlineMaxChars: 8_000,
    });
    assert.match(filePrompt, /Read the conversation transcript in file transcript\.txt/);
  });

  it("supports multimodal images in both user and tool turns (jpeg/png/webp/gif)", () => {
    const req = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [
        {
          role: "user",
          content: [
            { type: "text", text: "What is on screen?" },
            { type: "image_url", image_url: { url: PNG_DATA_URL } },
            { type: "image_url", image_url: { url: JPEG_DATA_URL } },
          ],
        },
        {
          role: "assistant",
          content: null,
          tool_calls: [
            {
              id: "call_obs_1",
              type: "function",
              function: { name: "screenshot", arguments: "{}" },
            },
          ],
        },
        {
          role: "tool",
          tool_call_id: "call_obs_1",
          name: "screenshot",
          content: [
            { type: "text", text: "Captured fresh screen." },
            { type: "image_url", image_url: { url: WEBP_DATA_URL } },
            { type: "image_url", image_url: GIF_DATA_URL },
          ],
        },
      ],
    });

    assert.equal(req.images.length, 4);
    assert.deepEqual(
      req.images.map((img) => img.filename),
      ["image-1.png", "image-2.jpg", "image-3.webp", "image-4.gif"],
    );
    assert.match(req.transcript, /\[Attached image: image-1\.png\]/);
    assert.match(req.transcript, /\[TOOL_CALL id=call_obs_1 name=screenshot arguments=\{\}\]/);
    assert.match(req.transcript, /\[TOOL_RESULT tool_call_id=call_obs_1 name=screenshot\]/);
    assert.match(req.transcript, /\[Attached image: image-3\.webp\]/);
    assert.match(req.transcript, /\[Attached image: image-4\.gif\]/);

    const prompt = buildAgyPrompt({
      transcript: req.transcript,
      transcriptFile: "transcript.txt",
      imageFiles: req.images.map((i) => i.filename),
    });
    assert.match(prompt, /inspect all 4 attached images in order: image-1\.png, image-2\.jpg, image-3\.webp, image-4\.gif/);
  });

  it("rejects remote HTTP image URLs, unsupported MIME types, and excessive image counts", () => {
    assert.throws(
      () =>
        parseChatCompletionRequest({
          model: "gemini-4-hydrogen-low",
          messages: [
            {
              role: "user",
              content: [{ type: "image_url", image_url: { url: "https://example.com/a.png" } }],
            },
          ],
        }),
      (err) => err instanceof BridgeRequestError && err.status === 400,
    );

    assert.throws(
      () =>
        parseChatCompletionRequest({
          model: "gemini-4-hydrogen-low",
          messages: [
            {
              role: "user",
              content: [{ type: "image_url", image_url: { url: "data:image/svg+xml;base64,PHN2Zz4=" } }],
            },
          ],
        }),
      BridgeRequestError,
    );

    assert.throws(
      () =>
        parseChatCompletionRequest(
          {
            model: "gemini-4-hydrogen-low",
            messages: [
              {
                role: "user",
                content: [
                  { type: "image_url", image_url: { url: PNG_DATA_URL } },
                  { type: "image_url", image_url: { url: PNG_DATA_URL } },
                ],
              },
            ],
          },
          { maxImages: 1 },
        ),
      /Too many images/,
    );
  });

  it("builds strict JSON schemas for tools and enforces tool_choice variants", () => {
    const tools = [
      {
        type: "function",
        function: {
          name: "tap",
          description: "Tap coordinates",
          parameters: {
            type: "object",
            properties: { x: { type: "number" }, y: { type: "number" } },
            required: ["x", "y"],
          },
        },
      },
      {
        type: "function",
        function: { name: "screenshot", description: "Capture screen" },
      },
    ];

    // auto
    const autoReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Open Settings" }],
      tools,
      tool_choice: "auto",
    });
    assert.equal(autoReq.useToolSchema, true);
    assert.equal(autoReq.jsonSchema.additionalProperties, false);
    assert.equal(autoReq.jsonSchema.properties.tool_calls.items.additionalProperties, false);
    assert.deepEqual(autoReq.jsonSchema.properties.tool_calls.items.properties.name.enum, [
      "tap",
      "screenshot",
    ]);
    assert.equal(autoReq.jsonSchema.properties.tool_calls.minItems, undefined);

    // required
    const reqChoice = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Tap button" }],
      tools,
      tool_choice: "required",
    });
    assert.equal(reqChoice.jsonSchema.properties.tool_calls.minItems, 1);

    // forced function
    const forcedReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Take screenshot" }],
      tools,
      tool_choice: { type: "function", function: { name: "screenshot" } },
    });
    assert.deepEqual(forcedReq.jsonSchema.properties.tool_calls.items.properties.name.enum, [
      "screenshot",
    ]);
    assert.equal(forcedReq.jsonSchema.properties.tool_calls.minItems, 1);

    // none disables tool schema
    const noneReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Just chat" }],
      tools,
      tool_choice: "none",
    });
    assert.equal(noneReq.useToolSchema, false);
    assert.equal(noneReq.jsonSchema, null);

    // undeclared forced tool rejected
    assert.throws(
      () =>
        parseChatCompletionRequest({
          model: "gemini-4-hydrogen-low",
          messages: [{ role: "user", content: "Hi" }],
          tools,
          tool_choice: { type: "function", function: { name: "nonexistent" } },
        }),
      /undeclared tool/,
    );

    // tool_choice required with empty tools rejected
    assert.throws(
      () =>
        parseChatCompletionRequest({
          model: "gemini-4-hydrogen-low",
          messages: [{ role: "user", content: "Hi" }],
          tools: [],
          tool_choice: "required",
        }),
      BridgeRequestError,
    );

    // direct buildToolCallSchema sanity
    const built = buildToolCallSchema([{ name: "a" }], "auto");
    assert.deepEqual(built.required, ["assistant_text", "tool_calls"]);
  });

  it("handles response_format json_object and json_schema", () => {
    const objReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Return JSON" }],
      response_format: { type: "json_object" },
    });
    assert.equal(objReq.useToolSchema, false);
    assert.equal(objReq.jsonSchema, null);
    assert.match(objReq.transcript, /single valid JSON object/);

    const customSchema = {
      type: "object",
      additionalProperties: false,
      required: ["ok"],
      properties: { ok: { type: "boolean" } },
    };
    const schemaReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Return ok" }],
      response_format: {
        type: "json_schema",
        json_schema: { name: "status_check", schema: customSchema, strict: true },
      },
    });
    assert.deepEqual(schemaReq.jsonSchema, customSchema);

    // Empty tools[] is accepted (pi-ai sends tools: [] when history has tool calls).
    const emptyToolsReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Summarize" }],
      tools: [],
    });
    assert.equal(emptyToolsReq.useToolSchema, false);
    assert.equal(emptyToolsReq.toolChoice, "none");
    assert.equal(emptyToolsReq.jsonSchema, null);
  });
});

describe("protocol.mjs output parsing, SSE formatting, redaction, and limiter", () => {
  it("parses plain text output and maps usage fields", () => {
    const req = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Reply with OK." }],
    });
    const stdout = JSON.stringify({
      status: "SUCCESS",
      response: "OK.\n",
      usage: {
        input_tokens: 1200,
        output_tokens: 18,
        thinking_tokens: 12,
        cache_read_tokens: 400,
        total_tokens: 1218,
      },
    });

    const parsed = parseAgyOutput(stdout, req);
    assert.equal(parsed.content, "OK.");
    assert.deepEqual(parsed.toolCalls, []);
    assert.equal(parsed.finishReason, "stop");
    assert.deepEqual(parsed.usage, {
      prompt_tokens: 1200,
      completion_tokens: 18,
      total_tokens: 1218,
      prompt_tokens_details: { cached_tokens: 400 },
      completion_tokens_details: { reasoning_tokens: 12 },
    });

    const completion = toChatCompletionResponse(req.model, parsed, {
      id: "chatcmpl-fixed",
      created: 1700000000,
    });
    assert.equal(completion.id, "chatcmpl-fixed");
    assert.equal(completion.object, "chat.completion");
    assert.equal(completion.choices[0].message.content, "OK.");
    assert.equal(completion.choices[0].finish_reason, "stop");
  });

  it("parses structured tool calls, validates names/arguments, and emits valid SSE frames", () => {
    const req = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      stream: true,
      stream_options: { include_usage: true },
      messages: [{ role: "user", content: "Tap 10, 20" }],
      tools: [
        {
          type: "function",
          function: {
            name: "tap",
            parameters: { type: "object", properties: { x: { type: "number" }, y: { type: "number" } } },
          },
        },
      ],
    });

    const stdout = JSON.stringify({
      status: "SUCCESS",
      response: '{"assistant_text":"Tapping now.","tool_calls":[{"name":"tap","arguments_json":"{\\"x\\":10,\\"y\\":20}"}]}',
      structured_output: {
        assistant_text: "Tapping now.",
        tool_calls: [{ name: "tap", arguments_json: '{"x":10,"y":20}' }],
      },
      usage: { input_tokens: 500, output_tokens: 40, thinking_tokens: 10, cache_read_tokens: 0, total_tokens: 540 },
    });

    let seq = 0;
    const parsed = parseAgyOutput(stdout, req, { idGenerator: () => `abc000${++seq}` });
    assert.equal(parsed.finishReason, "tool_calls");
    assert.equal(parsed.content, "Tapping now.");
    assert.equal(parsed.toolCalls.length, 1);
    assert.equal(parsed.toolCalls[0].id, "call_abc0001");
    assert.equal(parsed.toolCalls[0].type, "function");
    assert.equal(parsed.toolCalls[0].function.name, "tap");
    assert.equal(parsed.toolCalls[0].function.arguments, '{"x":10,"y":20}');

    const frames = toChatCompletionStreamFrames(req.model, parsed, {
      id: "chatcmpl-stream1",
      created: 1700000001,
      includeUsage: true,
    });
    assert.equal(frames.length, 5);
    assert.deepEqual(frames[0].choices[0].delta, { role: "assistant" });
    assert.deepEqual(frames[1].choices[0].delta, { content: "Tapping now." });
    assert.deepEqual(frames[2].choices[0].delta, {
      tool_calls: [
        {
          index: 0,
          id: "call_abc0001",
          type: "function",
          function: { name: "tap", arguments: '{"x":10,"y":20}' },
        },
      ],
    });
    assert.equal(frames[3].choices[0].finish_reason, "tool_calls");
    assert.deepEqual(frames[4].choices, []);
    assert.equal(frames[4].usage.total_tokens, 540);

    const sse = formatSSEStream(frames);
    assert.ok(sse.endsWith("data: [DONE]\n\n"));
    const dataLines = sse
      .trim()
      .split("\n\n")
      .map((block) => block.replace(/^data: /, ""));
    assert.equal(dataLines.length, 6);
    assert.equal(dataLines[5], "[DONE]");
    assert.equal(JSON.parse(dataLines[2]).choices[0].delta.tool_calls[0].id, "call_abc0001");
  });

  it("falls back to fenced response JSON for tools and validates json_object / json_schema outputs", () => {
    const toolReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Tap" }],
      tools: [{ type: "function", function: { name: "tap" } }],
    });
    const fencedStdout = JSON.stringify({
      status: "SUCCESS",
      response: '```json\n{"assistant_text":"","tool_calls":[{"name":"tap","arguments_json":"{\\"x\\":1}"}]}\n```',
    });
    const parsedTools = parseAgyOutput(fencedStdout, toolReq, { idGenerator: () => "fallback1" });
    assert.equal(parsedTools.content, null);
    assert.equal(parsedTools.finishReason, "tool_calls");
    assert.equal(parsedTools.toolCalls[0].id, "call_fallback1");
    assert.equal(parsedTools.toolCalls[0].function.arguments, '{"x":1}');

    const objReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "JSON please" }],
      response_format: { type: "json_object" },
    });
    const objParsed = parseAgyOutput(
      JSON.stringify({ status: "SUCCESS", response: '```json\n{"ok":true}\n```' }),
      objReq,
    );
    assert.equal(objParsed.content, '{"ok":true}');
    assert.throws(
      () => parseAgyOutput(JSON.stringify({ status: "SUCCESS", response: "[1,2,3]" }), objReq),
      BridgeUpstreamError,
    );

    const schemaReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Schema please" }],
      response_format: {
        type: "json_schema",
        json_schema: {
          name: "check",
          schema: { type: "object", properties: { ok: { type: "boolean" } }, required: ["ok"] },
        },
      },
    });
    const schemaParsed = parseAgyOutput(
      JSON.stringify({ status: "SUCCESS", structured_output: { ok: true }, response: '{"ok":true}' }),
      schemaReq,
    );
    assert.equal(schemaParsed.content, '{"ok":true}');
  });

  it("rejects undeclared tools, wrong forced tool, missing required call, and bad arguments_json", () => {
    const baseReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Do action" }],
      tools: [
        { type: "function", function: { name: "tap" } },
        { type: "function", function: { name: "swipe" } },
      ],
      tool_choice: "required",
    });

    // Undeclared tool name
    assert.throws(
      () =>
        parseAgyOutput(
          JSON.stringify({
            status: "SUCCESS",
            structured_output: {
              assistant_text: "",
              tool_calls: [{ name: "exec_shell", arguments_json: "{}" }],
            },
          }),
          baseReq,
        ),
      (err) => err instanceof BridgeUpstreamError && /undeclared tool/.test(err.message),
    );

    // Empty tool_calls when required
    assert.throws(
      () =>
        parseAgyOutput(
          JSON.stringify({
            status: "SUCCESS",
            structured_output: { assistant_text: "No call", tool_calls: [] },
          }),
          baseReq,
        ),
      (err) => err instanceof BridgeUpstreamError && /required tool call/.test(err.message),
    );

    // Invalid JSON in arguments_json
    assert.throws(
      () =>
        parseAgyOutput(
          JSON.stringify({
            status: "SUCCESS",
            structured_output: {
              assistant_text: "",
              tool_calls: [{ name: "tap", arguments_json: "{bad json" }],
            },
          }),
          baseReq,
        ),
      (err) => err instanceof BridgeUpstreamError && /invalid JSON/.test(err.message),
    );

    // Array instead of JSON object in arguments_json
    assert.throws(
      () =>
        parseAgyOutput(
          JSON.stringify({
            status: "SUCCESS",
            structured_output: {
              assistant_text: "",
              tool_calls: [{ name: "tap", arguments_json: "[1,2,3]" }],
            },
          }),
          baseReq,
        ),
      (err) => err instanceof BridgeUpstreamError && /JSON object/.test(err.message),
    );

    // Wrong tool when forced to specific function
    const forcedReq = parseChatCompletionRequest({
      model: "gemini-4-hydrogen-low",
      messages: [{ role: "user", content: "Do swipe" }],
      tools: [
        { type: "function", function: { name: "tap" } },
        { type: "function", function: { name: "swipe" } },
      ],
      tool_choice: { type: "function", function: { name: "swipe" } },
    });
    assert.throws(
      () =>
        parseAgyOutput(
          JSON.stringify({
            status: "SUCCESS",
            structured_output: {
              assistant_text: "",
              tool_calls: [{ name: "tap", arguments_json: "{}" }],
            },
          }),
          forcedReq,
        ),
      (err) => err instanceof BridgeUpstreamError && /instead of required tool "swipe"/.test(err.message),
    );
  });

  it("redacts bearer tokens, URL-encoded secrets, and API key patterns", () => {
    const secret = "tok+secret/value=123456";
    const syntheticGoogleKey = ["AIza", "SyTestRedactionOnly1234567890abcd"].join("");
    const syntheticSkKey = ["sk-", "testredactionkeyvalue123456"].join("");
    const text =
      `Failed with Authorization: Bearer ${secret} and token=${encodeURIComponent(secret)} ` +
      `and ?api_key=abc123456789 and ${syntheticGoogleKey} and ${syntheticSkKey}`;
    const redacted = redactSecrets(text, [secret]);
    assert.ok(!redacted.includes(secret));
    assert.ok(!redacted.includes(encodeURIComponent(secret)));
    assert.ok(!redacted.includes("abc123456789"));
    assert.ok(!redacted.includes(syntheticGoogleKey));
    assert.ok(!redacted.includes(syntheticSkKey));
    assert.match(redacted, /\[redacted\]/);
  });

  it("identifies bridge temp directories and enforces limiter concurrency", async () => {
    assert.equal(isBridgeTempDirName("req-123e4567-e89b-12d3-a456-426614174000"), true);
    assert.equal(isBridgeTempDirName("keep-user-folder"), false);

    const limit = createLimiter(2);
    let active = 0;
    let peak = 0;
    const results = await Promise.all(
      [1, 2, 3, 4, 5].map((n) =>
        limit(async () => {
          active += 1;
          peak = Math.max(peak, active);
          await new Promise((r) => setTimeout(r, 20));
          active -= 1;
          return n * 10;
        }),
      ),
    );
    assert.equal(peak, 2);
    assert.deepEqual(results, [10, 20, 30, 40, 50]);
  });
});
