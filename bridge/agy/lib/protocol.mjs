import { randomUUID } from "node:crypto";
import { isValidModelId } from "./models.mjs";

export const MAX_BRIDGE_IMAGES = 12;
export const INLINE_TRANSCRIPT_MAX_CHARS = 8_000;

export const TOOL_CALLS_OPEN = "<tool_calls>";
export const TOOL_CALLS_CLOSE = "</tool_calls>";

const ALLOWED_ROLES = new Set(["system", "developer", "user", "assistant", "tool"]);
const TOOL_NAME_PATTERN = /^[A-Za-z0-9_.:-]{1,128}$/;
const DATA_URL_PATTERN = /^data:image\/(jpeg|jpg|png|webp|gif);base64,([A-Za-z0-9+/=\r\n\t ]+)$/i;
const TEMP_DIR_PATTERN =
  /^req-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export class BridgeRequestError extends Error {
  constructor(message, options = {}) {
    super(message);
    this.name = "BridgeRequestError";
    this.status = options.status ?? 400;
    this.type = options.type ?? "invalid_request_error";
    this.code = options.code ?? null;
  }
}

export class BridgeUpstreamError extends Error {
  constructor(message, options = {}) {
    super(message);
    this.name = "BridgeUpstreamError";
    this.status = options.status ?? 502;
    this.type = options.type ?? "upstream_error";
    this.code = options.code ?? null;
  }
}

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function nonNegInt(value) {
  const num = Number(value);
  return Number.isFinite(num) && num > 0 ? Math.floor(num) : 0;
}

export function isBridgeTempDirName(name) {
  return typeof name === "string" && TEMP_DIR_PATTERN.test(name);
}

/**
 * Redact known secrets (raw, trimmed, URL-encoded) plus common bearer/API-key patterns.
 */
export function redactSecrets(input, secrets = []) {
  let text = String(input ?? "");
  const expanded = [
    ...new Set(
      (Array.isArray(secrets) ? secrets : [secrets])
        .flatMap((value) => {
          if (typeof value !== "string") return [];
          const trimmed = value.trim();
          const candidates = [];
          if (value.length >= 4) candidates.push(value, encodeURIComponent(value));
          if (trimmed.length >= 4 && trimmed !== value) {
            candidates.push(trimmed, encodeURIComponent(trimmed));
          }
          return candidates;
        })
        .filter((item) => item.length >= 4),
    ),
  ].sort((a, b) => b.length - a.length);

  for (const secret of expanded) {
    text = text.replaceAll(secret, "[redacted]");
  }

  text = text.replace(/(authorization\s*:\s*bearer\s+)\S+/gi, "$1[redacted]");
  text = text.replace(/\b(bearer\s+)[A-Za-z0-9._~+/=-]{6,}/gi, "$1[redacted]");
  text = text.replace(/([?&](?:api[_-]?key|key|token|access_token)=)[^&\s"'<>]+/gi, "$1[redacted]");
  text = text.replace(/\b(?:AIza[0-9A-Za-z_-]{20,}|sk-[A-Za-z0-9_-]{16,})\b/g, "[redacted]");
  return text;
}

function parseImageDataUrl(rawUrl, images, maxImages) {
  if (images.length >= maxImages) {
    throw new BridgeRequestError(`Too many images: maximum ${maxImages} images per request.`);
  }
  const url = typeof rawUrl === "string" ? rawUrl.trim() : "";
  const match = DATA_URL_PATTERN.exec(url);
  if (!match) {
    throw new BridgeRequestError(
      "Unsupported image_url: only base64 data:image/(jpeg|jpg|png|webp|gif) URLs are allowed.",
    );
  }
  const subtype = match[1].toLowerCase();
  const ext = subtype === "jpeg" ? "jpg" : subtype;
  const base64Body = match[2].replace(/\s+/g, "");
  if (!base64Body || base64Body.length % 4 === 1) {
    throw new BridgeRequestError("Invalid base64 image payload.");
  }
  const data = Buffer.from(base64Body, "base64");
  if (data.length === 0) {
    throw new BridgeRequestError("Empty base64 image payload.");
  }
  const filename = `image-${images.length + 1}.${ext}`;
  const entry = {
    index: images.length,
    filename,
    ext,
    mimeType: `image/${subtype === "jpg" ? "jpeg" : subtype}`,
    data,
  };
  images.push(entry);
  return entry;
}

function extractParts(content, { allowImages, images, maxImages }) {
  if (content === null || content === undefined) {
    return { text: "", attachedImages: [] };
  }
  if (typeof content === "string") {
    return { text: content, attachedImages: [] };
  }
  if (!Array.isArray(content)) {
    throw new BridgeRequestError("Message content must be a string, null, or an array of content parts.");
  }

  const textSegments = [];
  const attachedImages = [];

  for (const part of content) {
    if (!isPlainObject(part) || typeof part.type !== "string") {
      throw new BridgeRequestError("Each message content part must be an object with a string type.");
    }
    if (part.type === "text" || part.type === "input_text") {
      if (typeof part.text !== "string") {
        throw new BridgeRequestError(`Content part "${part.type}" must have a string text field.`);
      }
      if (part.text.length > 0) textSegments.push(part.text);
      continue;
    }
    if (part.type === "image_url") {
      if (!allowImages) {
        throw new BridgeRequestError("image_url content parts are only allowed in user or tool messages.");
      }
      const rawUrl =
        typeof part.image_url === "string"
          ? part.image_url
          : isPlainObject(part.image_url)
            ? part.image_url.url
            : "";
      const img = parseImageDataUrl(rawUrl, images, maxImages);
      attachedImages.push(img.filename);
      textSegments.push(`[Attached image: ${img.filename}]`);
      continue;
    }
    throw new BridgeRequestError(`Unsupported content part type "${part.type}".`);
  }

  return { text: textSegments.join("\n"), attachedImages };
}

function parseTools(rawTools) {
  if (rawTools === undefined || rawTools === null) return [];
  if (!Array.isArray(rawTools)) {
    throw new BridgeRequestError("tools must be an array.");
  }
  const tools = [];
  const seen = new Set();
  for (const entry of rawTools) {
    if (!isPlainObject(entry) || entry.type !== "function" || !isPlainObject(entry.function)) {
      throw new BridgeRequestError('Each tool must have type "function" and a function definition.');
    }
    const fn = entry.function;
    if (typeof fn.name !== "string" || !TOOL_NAME_PATTERN.test(fn.name)) {
      throw new BridgeRequestError("Each tool function must have a valid name.");
    }
    if (seen.has(fn.name)) {
      throw new BridgeRequestError(`Duplicate tool name "${fn.name}".`);
    }
    seen.add(fn.name);
    tools.push({
      name: fn.name,
      description: typeof fn.description === "string" ? fn.description : "",
      parameters: isPlainObject(fn.parameters)
        ? fn.parameters
        : { type: "object", properties: {} },
      strict: Boolean(fn.strict),
    });
  }
  return tools;
}

function parseToolChoice(rawChoice, tools) {
  if (rawChoice === undefined || rawChoice === null) {
    return tools.length > 0 ? "auto" : "none";
  }
  if (typeof rawChoice === "string") {
    if (rawChoice === "auto" || rawChoice === "none" || rawChoice === "required") {
      if (rawChoice === "required" && tools.length === 0) {
        throw new BridgeRequestError('tool_choice "required" requires at least one declared tool.');
      }
      return rawChoice;
    }
    throw new BridgeRequestError(`Unsupported tool_choice "${rawChoice}".`);
  }
  if (
    isPlainObject(rawChoice) &&
    rawChoice.type === "function" &&
    isPlainObject(rawChoice.function) &&
    typeof rawChoice.function.name === "string" &&
    rawChoice.function.name.length > 0
  ) {
    const targetName = rawChoice.function.name;
    if (!tools.some((tool) => tool.name === targetName)) {
      throw new BridgeRequestError(`tool_choice references undeclared tool "${targetName}".`);
    }
    return { type: "function", function: { name: targetName } };
  }
  throw new BridgeRequestError("Unsupported tool_choice value.");
}

function parseResponseFormat(rawFormat) {
  if (rawFormat === undefined || rawFormat === null) return null;
  if (!isPlainObject(rawFormat) || typeof rawFormat.type !== "string") {
    throw new BridgeRequestError("response_format must be an object with a string type.");
  }
  if (rawFormat.type === "text") {
    return { type: "text" };
  }
  if (rawFormat.type === "json_object") {
    return { type: "json_object" };
  }
  if (rawFormat.type === "json_schema") {
    const spec = rawFormat.json_schema;
    if (!isPlainObject(spec) || !isPlainObject(spec.schema)) {
      throw new BridgeRequestError("response_format json_schema requires a json_schema.schema object.");
    }
    return {
      type: "json_schema",
      json_schema: {
        name: typeof spec.name === "string" && spec.name.trim() ? spec.name.trim() : "response",
        description: typeof spec.description === "string" ? spec.description : "",
        schema: spec.schema,
        strict: Boolean(spec.strict),
      },
    };
  }
  throw new BridgeRequestError(`Unsupported response_format type "${rawFormat.type}".`);
}

export function buildToolCallSchema(tools, toolChoice) {
  const allowedNames =
    isPlainObject(toolChoice) && toolChoice.type === "function"
      ? [toolChoice.function.name]
      : tools.map((tool) => tool.name);

  const toolCallsSchema = {
    type: "array",
    items: {
      type: "object",
      additionalProperties: false,
      required: ["name", "arguments_json"],
      properties: {
        name: allowedNames.length > 0 ? { type: "string", enum: allowedNames } : { type: "string" },
        arguments_json: { type: "string" },
      },
    },
  };

  if (
    toolChoice === "required" ||
    (isPlainObject(toolChoice) && toolChoice.type === "function")
  ) {
    toolCallsSchema.minItems = 1;
  }

  return {
    type: "object",
    additionalProperties: false,
    required: ["assistant_text", "tool_calls"],
    properties: {
      assistant_text: { type: "string" },
      tool_calls: toolCallsSchema,
    },
  };
}

export function buildTranscript({
  messages,
  tools,
  toolChoice,
  responseFormat,
  useToolSchema,
  toolStyle = "schema",
}) {
  const textStyle = toolStyle === "text";
  const lines = [];
  const leadingSystem = [];
  let dialogueStart = 0;
  while (
    dialogueStart < messages.length &&
    (messages[dialogueStart].role === "system" || messages[dialogueStart].role === "developer")
  ) {
    leadingSystem.push(messages[dialogueStart]);
    dialogueStart += 1;
  }
  const dialogueMessages = messages.slice(dialogueStart);

  if (!textStyle) {
    lines.push(
      "You are acting strictly as the assistant model behind an OpenAI-compatible Chat Completions API.",
      "Do NOT execute shell commands, do NOT edit files, and do NOT invoke your own local tools except to read any attached transcript or image files explicitly referenced in the prompt.",
    );
  }

  if (leadingSystem.length > 0) {
    lines.push("", "=== SYSTEM INSTRUCTIONS ===");
    for (const msg of leadingSystem) {
      if (msg.text) lines.push(msg.text);
    }
  }

  if (useToolSchema) {
    lines.push("", "=== AVAILABLE TOOLS ===");
    for (const tool of tools) {
      lines.push(
        JSON.stringify({
          name: tool.name,
          description: tool.description,
          parameters: tool.parameters,
        }),
      );
    }
    lines.push("", "=== TOOL CALLING CONTRACT ===");
    if (isPlainObject(toolChoice) && toolChoice.type === "function") {
      lines.push(
        `You MUST call the declared tool "${toolChoice.function.name}" (at least 1 call, only this tool name).`,
      );
    } else if (toolChoice === "required") {
      lines.push("You MUST call at least one declared tool.");
    } else {
      lines.push(
        "Decide whether to call one or more declared tools or reply directly to the user.",
      );
    }
    if (textStyle) {
      lines.push(
        "To reply, write the reply as plain text.",
        "To call tools, end the message with exactly one block in this form and write nothing after it:",
        TOOL_CALLS_OPEN,
        '[{"name":"<declared tool name>","arguments":{}}]',
        TOOL_CALLS_CLOSE,
        'The block holds a valid JSON array. "arguments" is an object that matches the parameters schema of that tool.',
        "Before the block, write text only when a brief user-facing note is appropriate.",
      );
    } else {
      lines.push(
        'Return JSON matching the required schema: {"assistant_text": string, "tool_calls": [{"name": string, "arguments_json": string}]}.',
        'Every tool_calls[i].name MUST exactly match one of the declared tool names above.',
        'Every tool_calls[i].arguments_json MUST be a valid JSON-encoded object string matching that tool\'s parameters schema.',
        'When you are not calling any tool, return "tool_calls": [] and place your full response in "assistant_text".',
        'When calling tools, you may leave "assistant_text" as "" unless a brief user-facing note is appropriate.',
      );
    }
  } else if (tools.length > 0 && toolChoice === "none") {
    lines.push(
      "",
      "=== TOOL CALLING POLICY ===",
      "Tool calling is disabled (tool_choice: none). Reply directly in text and do not emit tool calls.",
    );
  }

  if (responseFormat?.type === "json_object") {
    lines.push(
      "",
      "=== RESPONSE FORMAT ===",
      useToolSchema && !textStyle
        ? 'When providing final text in "assistant_text", format "assistant_text" as a valid JSON object string.'
        : "Return ONLY a single valid JSON object with no markdown fences and no surrounding commentary.",
    );
  } else if (responseFormat?.type === "json_schema") {
    lines.push(
      "",
      "=== RESPONSE FORMAT ===",
      `Return valid JSON conforming strictly to schema "${responseFormat.json_schema.name}": ${JSON.stringify(responseFormat.json_schema.schema)}`,
    );
  }

  lines.push("", "=== CONVERSATION ===");
  for (const msg of dialogueMessages) {
    if (msg.role === "system" || msg.role === "developer") {
      lines.push(`[${msg.role.toUpperCase()}]`);
      if (msg.text) lines.push(msg.text);
    } else if (msg.role === "user") {
      lines.push("[USER]");
      if (msg.text) lines.push(msg.text);
    } else if (msg.role === "assistant") {
      lines.push("[ASSISTANT]");
      if (msg.text) lines.push(msg.text);
      if (textStyle && msg.toolCalls.length > 0) {
        // Earlier calls read exactly like the block the model has to write now.
        const calls = msg.toolCalls.map(
          (tc) => `{"name":${JSON.stringify(tc.name)},"arguments":${tc.arguments || "{}"}}`,
        );
        lines.push(TOOL_CALLS_OPEN, `[${calls.join(",")}]`, TOOL_CALLS_CLOSE);
      } else {
        for (const tc of msg.toolCalls) {
          lines.push(`[TOOL_CALL id=${tc.id} name=${tc.name} arguments=${tc.arguments}]`);
        }
      }
    } else if (msg.role === "tool") {
      const meta = [`tool_call_id=${msg.toolCallId}`];
      if (msg.name) meta.push(`name=${msg.name}`);
      lines.push(`[TOOL_RESULT ${meta.join(" ")}]`);
      if (msg.text) lines.push(msg.text);
    }
    lines.push("");
  }

  lines.push("Respond now as the ASSISTANT for the next turn.");
  return lines.join("\n").trim() + "\n";
}

/** The transcript for an engine that gets plain text back, with tool calls in a tagged block. */
export function buildTextTranscript(request) {
  return buildTranscript({ ...request, toolStyle: "text" });
}

export function buildAgyPrompt({
  transcript,
  transcriptFile = "transcript.txt",
  imageFiles = [],
  useToolSchema = false,
  responseFormat = null,
  inlineMaxChars = INLINE_TRANSCRIPT_MAX_CHARS,
}) {
  const files = Array.isArray(imageFiles)
    ? imageFiles.filter((file) => typeof file === "string" && file.length > 0)
    : [];

  const outputNote = useToolSchema
    ? " Return ONLY the JSON object matching the enforced schema."
    : responseFormat?.type === "json_object"
      ? " Return ONLY a single valid JSON object."
      : responseFormat?.type === "json_schema"
        ? " Return ONLY valid JSON matching the enforced schema."
        : " Reply directly as the assistant without meta-commentary.";

  // Fast inline path for short text-only turns (avoids an extra read_file round-trip).
  if (files.length === 0 && transcript.length <= inlineMaxChars) {
    return (
      "Do NOT invoke any local tools, do NOT run shell commands, and do NOT edit files." +
      outputNote +
      "\n\n" +
      transcript
    );
  }

  if (files.length === 0) {
    return (
      `Read the conversation transcript in file ${transcriptFile} ` +
      "(in the current directory; use your file-reading tool only, do not run commands, do not edit files)." +
      outputNote
    );
  }

  if (files.length === 1) {
    return (
      `Read the conversation transcript in file ${transcriptFile} and inspect the attached image ${files[0]} ` +
      "(both are in the current directory; use your file-reading tool only, do not run commands, do not edit files)." +
      outputNote
    );
  }

  return (
    `Read the conversation transcript in file ${transcriptFile} and inspect all ${files.length} attached images in order: ${files.join(", ")} ` +
    "(all files are in the current directory; use your file-reading tool only, do not run commands, do not edit files)." +
    outputNote
  );
}

/**
 * Validate and normalize an OpenAI `/v1/chat/completions` JSON body.
 */
export function parseChatCompletionRequest(body, options = {}) {
  const maxImages =
    Number.isInteger(options.maxImages) && options.maxImages >= 0
      ? options.maxImages
      : MAX_BRIDGE_IMAGES;

  if (!isPlainObject(body)) {
    throw new BridgeRequestError("Request body must be a JSON object.");
  }
  if (!isValidModelId(body.model)) {
    throw new BridgeRequestError(
      "Invalid model ID: expected 1-81 characters matching ^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$.",
    );
  }
  if (body.stream !== undefined && typeof body.stream !== "boolean") {
    throw new BridgeRequestError("stream must be a boolean.");
  }
  if (body.stream_options !== undefined && body.stream_options !== null && !isPlainObject(body.stream_options)) {
    throw new BridgeRequestError("stream_options must be an object.");
  }
  if (!Array.isArray(body.messages) || body.messages.length === 0) {
    throw new BridgeRequestError("messages must be a non-empty array.");
  }

  const images = [];
  const messages = [];
  let hasMeaningfulContent = false;

  for (const rawMsg of body.messages) {
    if (!isPlainObject(rawMsg) || typeof rawMsg.role !== "string" || !ALLOWED_ROLES.has(rawMsg.role)) {
      throw new BridgeRequestError(
        `Invalid message role "${String(rawMsg?.role ?? "")}": expected system, developer, user, assistant, or tool.`,
      );
    }

    const role = rawMsg.role;
    if (role === "system" || role === "developer") {
      const { text } = extractParts(rawMsg.content, { allowImages: false, images, maxImages });
      if (text.trim().length > 0) hasMeaningfulContent = true;
      messages.push({ role, text });
      continue;
    }

    if (role === "user") {
      const { text, attachedImages } = extractParts(rawMsg.content, {
        allowImages: true,
        images,
        maxImages,
      });
      if (text.trim().length > 0 || attachedImages.length > 0) hasMeaningfulContent = true;
      messages.push({ role, text, attachedImages });
      continue;
    }

    if (role === "assistant") {
      const { text } = extractParts(rawMsg.content, { allowImages: false, images, maxImages });
      const toolCalls = [];
      if (rawMsg.tool_calls !== undefined && rawMsg.tool_calls !== null) {
        if (!Array.isArray(rawMsg.tool_calls)) {
          throw new BridgeRequestError("assistant.tool_calls must be an array.");
        }
        for (const tc of rawMsg.tool_calls) {
          if (!isPlainObject(tc) || !isPlainObject(tc.function) || typeof tc.function.name !== "string") {
            throw new BridgeRequestError("Each assistant tool_call must include function.name.");
          }
          const rawArgs = tc.function.arguments;
          const args =
            typeof rawArgs === "string"
              ? rawArgs
              : isPlainObject(rawArgs)
                ? JSON.stringify(rawArgs)
                : "{}";
          toolCalls.push({
            id: typeof tc.id === "string" && tc.id.length > 0 ? tc.id : "call_prev",
            name: tc.function.name,
            arguments: args,
          });
        }
      }
      if (text.trim().length > 0 || toolCalls.length > 0) hasMeaningfulContent = true;
      messages.push({ role, text, toolCalls });
      continue;
    }

    // role === "tool"
    const { text, attachedImages } = extractParts(rawMsg.content, {
      allowImages: true,
      images,
      maxImages,
    });
    const toolCallId =
      typeof rawMsg.tool_call_id === "string" && rawMsg.tool_call_id.length > 0
        ? rawMsg.tool_call_id
        : "unknown";
    const name = typeof rawMsg.name === "string" ? rawMsg.name : "";
    if (text.trim().length > 0 || attachedImages.length > 0) hasMeaningfulContent = true;
    messages.push({ role, toolCallId, name, text, attachedImages });
  }

  if (!hasMeaningfulContent) {
    throw new BridgeRequestError("messages must include at least one non-empty text, image, or tool call.");
  }

  const tools = parseTools(body.tools);
  const toolChoice = parseToolChoice(body.tool_choice, tools);
  const responseFormat = parseResponseFormat(body.response_format);
  const useToolSchema = tools.length > 0 && toolChoice !== "none";

  let jsonSchema = null;
  if (useToolSchema) {
    jsonSchema = buildToolCallSchema(tools, toolChoice);
  } else if (responseFormat?.type === "json_schema") {
    jsonSchema = responseFormat.json_schema.schema;
  }

  const transcript = buildTranscript({
    messages,
    tools,
    toolChoice,
    responseFormat,
    useToolSchema,
  });

  return {
    model: body.model,
    stream: Boolean(body.stream),
    includeUsage: Boolean(body.stream_options?.include_usage),
    messages,
    images,
    tools,
    toolChoice,
    responseFormat,
    useToolSchema,
    jsonSchema,
    transcript,
  };
}

function stripMarkdownFences(text) {
  return String(text ?? "")
    .trim()
    .replace(/^```(?:json)?\s*/i, "")
    .replace(/\s*```$/, "")
    .trim();
}

function extractAgyJsonEnvelope(stdout) {
  const raw = String(stdout ?? "").trim();
  if (!raw) {
    throw new BridgeUpstreamError("agy returned empty stdout.");
  }
  try {
    const direct = JSON.parse(raw);
    if (isPlainObject(direct)) return direct;
  } catch {
    // Fall through to scanning for embedded JSON object.
  }

  const start = raw.indexOf("{");
  const end = raw.lastIndexOf("}");
  if (start < 0 || end <= start) {
    throw new BridgeUpstreamError(`agy returned non-JSON output: ${raw.slice(-200)}`);
  }
  try {
    const sliced = JSON.parse(raw.slice(start, end + 1));
    if (!isPlainObject(sliced)) {
      throw new Error("Root JSON value is not an object.");
    }
    return sliced;
  } catch (error) {
    throw new BridgeUpstreamError(`Failed to parse agy JSON output: ${error.message}`);
  }
}

function mapUsage(rawUsage) {
  const usage = isPlainObject(rawUsage) ? rawUsage : {};
  const promptTokens = nonNegInt(usage.input_tokens);
  const completionTokens = nonNegInt(usage.output_tokens);
  const thinkingTokens = nonNegInt(usage.thinking_tokens);
  const cacheReadTokens = Math.min(promptTokens, nonNegInt(usage.cache_read_tokens));
  const totalTokens = nonNegInt(usage.total_tokens) || promptTokens + completionTokens;

  return {
    prompt_tokens: promptTokens,
    completion_tokens: completionTokens,
    total_tokens: totalTokens,
    prompt_tokens_details: {
      cached_tokens: cacheReadTokens,
    },
    completion_tokens_details: {
      reasoning_tokens: thinkingTokens,
    },
  };
}

function makeCallId(idGenerator) {
  const raw = String(idGenerator()).replace(/[^A-Za-z0-9]/g, "");
  return `call_${(raw || randomUUID().replace(/-/g, "")).slice(0, 24)}`;
}

/** Check the calls a model returned against the declared tools and give them OpenAI's shape. */
function validateToolCalls(calls, request, idGenerator) {
  const declaredNames = new Set(request.tools.map((tool) => tool.name));
  const forcedName =
    isPlainObject(request.toolChoice) && request.toolChoice.type === "function"
      ? request.toolChoice.function.name
      : null;

  const toolCalls = [];
  for (const call of calls) {
    if (!isPlainObject(call)) {
      throw new BridgeUpstreamError("Each returned tool call must be an object.");
    }
    if (typeof call.name !== "string" || !declaredNames.has(call.name)) {
      throw new BridgeUpstreamError(`Model returned undeclared tool "${String(call.name ?? "")}".`);
    }
    if (forcedName && call.name !== forcedName) {
      throw new BridgeUpstreamError(
        `Model returned tool "${call.name}" instead of required tool "${forcedName}".`,
      );
    }
    if (typeof call.arguments_json !== "string") {
      throw new BridgeUpstreamError(`Tool "${call.name}" returned non-string arguments_json.`);
    }
    let parsedArgs;
    try {
      parsedArgs = JSON.parse(call.arguments_json);
    } catch {
      throw new BridgeUpstreamError(`Tool "${call.name}" returned invalid JSON in arguments_json.`);
    }
    if (!isPlainObject(parsedArgs)) {
      throw new BridgeUpstreamError(
        `Tool "${call.name}" arguments_json must decode to a JSON object.`,
      );
    }
    toolCalls.push({
      id: makeCallId(idGenerator),
      type: "function",
      function: { name: call.name, arguments: JSON.stringify(parsedArgs) },
    });
  }

  if ((request.toolChoice === "required" || forcedName) && toolCalls.length === 0) {
    throw new BridgeUpstreamError("Model did not return a required tool call.");
  }
  return toolCalls;
}

// A code fence the model may open right before the block; it belongs to neither the text nor the call.
const TRAILING_FENCE = /(?:\s*`{1,3}[a-zA-Z]*)?\s*$/;

/**
 * Returns a function that takes the text so far and gives the part that is new and safe to show: it
 * holds back whatever may still turn out to be the start of a tool-call block.
 */
export function createTextStreamFilter(request) {
  let sent = 0;
  // JSON answers are checked as a whole before the client sees them.
  const buffered = Boolean(request.responseFormat) && request.responseFormat.type !== "text";
  return (raw) => {
    if (buffered) return "";
    const text = raw.trimStart();
    let end = text.length;
    if (request.useToolSchema) {
      const tag = text.indexOf(TOOL_CALLS_OPEN);
      if (tag >= 0) {
        end = tag;
      } else {
        for (let size = Math.min(TOOL_CALLS_OPEN.length - 1, text.length); size > 0; size -= 1) {
          if (text.endsWith(TOOL_CALLS_OPEN.slice(0, size))) {
            end = text.length - size;
            break;
          }
        }
      }
    }
    const tail = text.slice(Math.max(0, end - 64), end);
    end -= tail.length - tail.replace(TRAILING_FENCE, "").length;
    if (end <= sent) return "";
    const delta = text.slice(sent, end);
    sent = end;
    return delta;
  };
}

/** Parse a plain-text answer (see `buildTextTranscript`) into the shape `parseAgyOutput` returns. */
export function parseTextCompletion(raw, request, options = {}) {
  const idGenerator =
    typeof options.idGenerator === "function" ? options.idGenerator : () => randomUUID();
  const text = String(raw ?? "").trim();
  const finishReason = options.truncated ? "length" : "stop";

  if (request.useToolSchema) {
    const start = text.indexOf(TOOL_CALLS_OPEN);
    const content = start < 0 ? text : text.slice(0, start).replace(TRAILING_FENCE, "");
    let toolCalls = [];
    try {
      let calls = [];
      if (start >= 0) {
        const body = text.slice(start + TOOL_CALLS_OPEN.length);
        const close = body.lastIndexOf(TOOL_CALLS_CLOSE);
        try {
          calls = JSON.parse(stripMarkdownFences(close < 0 ? body : body.slice(0, close)));
        } catch (error) {
          throw new BridgeUpstreamError(`The block is not valid JSON (${error.message}).`);
        }
        if (isPlainObject(calls)) calls = [calls];
        if (!Array.isArray(calls)) throw new BridgeUpstreamError("The block is not a JSON array.");
      }
      toolCalls = validateToolCalls(
        calls.map((call) =>
          isPlainObject(call)
            ? {
                name: call.name,
                arguments_json:
                  typeof call.arguments === "string"
                    ? call.arguments
                    : JSON.stringify(call.arguments ?? {}),
              }
            : call,
        ),
        request,
        idGenerator,
      );
    } catch (error) {
      error.code = "bad_tool_calls";
      error.content = content;
      throw error;
    }
    if (toolCalls.length > 0) {
      return { content: content || null, toolCalls, finishReason: "tool_calls" };
    }
    if (!content) throw new BridgeUpstreamError("agy returned an empty response.");
    return { content, toolCalls, finishReason };
  }

  if (!text) throw new BridgeUpstreamError("agy returned an empty response.");
  const answerType = request.responseFormat?.type;
  if (answerType === "json_object" || answerType === "json_schema") {
    let value;
    try {
      value = JSON.parse(stripMarkdownFences(text));
    } catch {
      throw new BridgeUpstreamError(`agy returned invalid JSON for response_format ${answerType}.`);
    }
    if (answerType === "json_object" && !isPlainObject(value)) {
      throw new BridgeUpstreamError("response_format json_object requires a JSON object response.");
    }
    return { content: JSON.stringify(value), toolCalls: [], finishReason };
  }
  return { content: text, toolCalls: [], finishReason };
}

/**
 * Parse `agy --output-format json` stdout and validate against the parsed request contract.
 */
export function parseAgyOutput(stdout, request, options = {}) {
  const idGenerator =
    typeof options.idGenerator === "function" ? options.idGenerator : () => randomUUID();

  const out = extractAgyJsonEnvelope(stdout);
  if (out.status !== "SUCCESS") {
    const detail = String(out.error ?? out.response ?? "").trim().slice(0, 240);
    throw new BridgeUpstreamError(
      `agy failed (${out.status ?? "unknown"})${detail ? `: ${detail}` : "."}`,
    );
  }

  const usage = mapUsage(out.usage);

  if (request.useToolSchema) {
    let payload = null;
    if (isPlainObject(out.structured_output)) {
      payload = out.structured_output;
    } else if (typeof out.response === "string" && out.response.trim().length > 0) {
      try {
        const parsedResponse = JSON.parse(stripMarkdownFences(out.response));
        if (isPlainObject(parsedResponse)) payload = parsedResponse;
      } catch (error) {
        throw new BridgeUpstreamError(
          `agy returned invalid structured tool output: ${error.message}`,
        );
      }
    }

    if (!isPlainObject(payload)) {
      throw new BridgeUpstreamError("agy did not return structured tool output.");
    }
    if (payload.assistant_text !== undefined && payload.assistant_text !== null && typeof payload.assistant_text !== "string") {
      throw new BridgeUpstreamError("agy structured output assistant_text must be a string.");
    }
    if (!Array.isArray(payload.tool_calls)) {
      throw new BridgeUpstreamError("agy structured output tool_calls must be an array.");
    }

    const toolCalls = validateToolCalls(payload.tool_calls, request, idGenerator);

    const assistantText = typeof payload.assistant_text === "string" ? payload.assistant_text : "";
    const finishReason = toolCalls.length > 0 ? "tool_calls" : "stop";
    const content =
      toolCalls.length > 0
        ? assistantText.trim().length > 0
          ? assistantText
          : null
        : assistantText;

    return {
      content,
      toolCalls,
      finishReason,
      usage,
    };
  }

  // Non-tool completion (plain text, json_object, or json_schema)
  if (request.responseFormat?.type === "json_schema") {
    let rawJson;
    if (out.structured_output !== undefined) {
      rawJson = JSON.stringify(out.structured_output);
    } else if (typeof out.response === "string") {
      rawJson = stripMarkdownFences(out.response);
    } else {
      throw new BridgeUpstreamError("agy returned empty json_schema output.");
    }
    try {
      JSON.parse(rawJson);
    } catch {
      throw new BridgeUpstreamError("agy returned invalid JSON for response_format json_schema.");
    }
    return {
      content: rawJson,
      toolCalls: [],
      finishReason: "stop",
      usage,
    };
  }

  if (request.responseFormat?.type === "json_object") {
    let rawJson;
    if (isPlainObject(out.structured_output)) {
      rawJson = JSON.stringify(out.structured_output);
    } else if (typeof out.response === "string") {
      rawJson = stripMarkdownFences(out.response);
    } else {
      throw new BridgeUpstreamError("agy returned empty json_object output.");
    }
    let parsedObj;
    try {
      parsedObj = JSON.parse(rawJson);
    } catch {
      throw new BridgeUpstreamError("agy returned invalid JSON for response_format json_object.");
    }
    if (!isPlainObject(parsedObj)) {
      throw new BridgeUpstreamError("response_format json_object requires a JSON object response.");
    }
    return {
      content: JSON.stringify(parsedObj),
      toolCalls: [],
      finishReason: "stop",
      usage,
    };
  }

  if (typeof out.response !== "string") {
    throw new BridgeUpstreamError("agy returned an empty response.");
  }
  const text = out.response.replace(/\r?\n$/, "");
  if (text.trim().length === 0) {
    throw new BridgeUpstreamError("agy returned an empty response.");
  }

  return {
    content: text,
    toolCalls: [],
    finishReason: "stop",
    usage,
  };
}

export function toChatCompletionResponse(model, parsed, options = {}) {
  const id =
    typeof options.id === "string" && options.id.length > 0
      ? options.id
      : `chatcmpl-${randomUUID().replace(/-/g, "").slice(0, 24)}`;
  const created = Number.isInteger(options.created)
    ? options.created
    : Math.floor(Date.now() / 1000);

  const message = {
    role: "assistant",
    content: parsed.content,
  };
  if (parsed.toolCalls.length > 0) {
    message.tool_calls = parsed.toolCalls;
  }

  return {
    id,
    object: "chat.completion",
    created,
    model,
    choices: [
      {
        index: 0,
        message,
        finish_reason: parsed.finishReason,
      },
    ],
    usage: parsed.usage,
  };
}

export function toChatCompletionStreamFrames(model, parsed, options = {}) {
  const id =
    typeof options.id === "string" && options.id.length > 0
      ? options.id
      : `chatcmpl-${randomUUID().replace(/-/g, "").slice(0, 24)}`;
  const created = Number.isInteger(options.created)
    ? options.created
    : Math.floor(Date.now() / 1000);
  const includeUsage = Boolean(options.includeUsage);
  // Text the client already received as it was written: only the rest goes out here.
  const streamedText = options.streamedText ?? "";

  const base = {
    id,
    object: "chat.completion.chunk",
    created,
    model,
  };

  const frames = [];
  if (!streamedText) {
    frames.push({
      ...base,
      choices: [
        {
          index: 0,
          delta: { role: "assistant" },
          finish_reason: null,
        },
      ],
    });
  }

  const rest = (parsed.content ?? "").slice(streamedText.length);
  if (rest.length > 0) {
    frames.push({
      ...base,
      choices: [
        {
          index: 0,
          delta: { content: rest },
          finish_reason: null,
        },
      ],
    });
  }

  for (let index = 0; index < parsed.toolCalls.length; index += 1) {
    const tc = parsed.toolCalls[index];
    frames.push({
      ...base,
      choices: [
        {
          index: 0,
          delta: {
            tool_calls: [
              {
                index,
                id: tc.id,
                type: "function",
                function: {
                  name: tc.function.name,
                  arguments: tc.function.arguments,
                },
              },
            ],
          },
          finish_reason: null,
        },
      ],
    });
  }

  frames.push({
    ...base,
    choices: [
      {
        index: 0,
        delta: {},
        finish_reason: parsed.finishReason,
      },
    ],
  });

  if (includeUsage) {
    frames.push({
      ...base,
      choices: [],
      usage: parsed.usage,
    });
  }

  return frames;
}

/** The frame for text that arrives while the model still writes; the first one names the role. */
export function toChatCompletionTextFrame(model, text, { id, created, first }) {
  return {
    id,
    object: "chat.completion.chunk",
    created,
    model,
    choices: [
      {
        index: 0,
        delta: first ? { role: "assistant", content: text } : { content: text },
        finish_reason: null,
      },
    ],
  };
}

export function formatSSEStream(frames) {
  return (
    frames.map((frame) => `data: ${JSON.stringify(frame)}\n\n`).join("") +
    "data: [DONE]\n\n"
  );
}

export function createLimiter(maxConcurrency) {
  const max = Number.isInteger(maxConcurrency) && maxConcurrency > 0 ? maxConcurrency : 1;
  let active = 0;
  const queue = [];

  const pump = () => {
    while (active < max && queue.length > 0) {
      active += 1;
      const { task, resolve, reject } = queue.shift();
      Promise.resolve()
        .then(task)
        .then(resolve, reject)
        .finally(() => {
          active -= 1;
          pump();
        });
    }
  };

  const limit = (task) =>
    new Promise((resolve, reject) => {
      queue.push({ task, resolve, reject });
      pump();
    });

  limit.stats = () => ({ active, queued: queue.length, max });
  return limit;
}
