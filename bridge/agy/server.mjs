#!/usr/bin/env node
/**
 * OpenAI-compatible HTTP bridge for Poki iOS Custom Endpoint and Poki Agent CLI,
 * backed by the local Antigravity CLI (`agy`).
 */
import { createHash, randomUUID, timingSafeEqual } from "node:crypto";
import { realpathSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createAcpEngine } from "./lib/acp.mjs";
import { createModelRegistry, DEFAULT_MODELS_TTL_MS } from "./lib/models.mjs";
import {
  BridgeRequestError,
  BridgeUpstreamError,
  createLimiter,
  formatSSEStream,
  MAX_BRIDGE_IMAGES,
  parseAgyOutput,
  parseChatCompletionRequest,
  redactSecrets,
  toChatCompletionResponse,
  toChatCompletionStreamFrames,
  toChatCompletionTextFrame,
} from "./lib/protocol.mjs";
import { createAgyRunner, DEFAULT_TIMEOUT_MS } from "./lib/runner.mjs";

export const DEFAULT_HOST = "127.0.0.1";
export const DEFAULT_PORT = 8792;
export const DEFAULT_CONCURRENCY = 4;
export const DEFAULT_MAX_BODY_BYTES = 40 * 1024 * 1024;
/** How often a streaming response sends an SSE comment while agy works. */
export const DEFAULT_KEEP_ALIVE_MS = 10_000;
export const MIN_TOKEN_LENGTH = 16;

function parseNonNegativeInt(value, fallback, max = Number.MAX_SAFE_INTEGER) {
  if (value === undefined || value === null || value === "") return fallback;
  const parsed = Number.parseInt(String(value), 10);
  return Number.isInteger(parsed) && parsed >= 0 && parsed <= max ? parsed : fallback;
}

function parsePositiveInt(value, fallback) {
  if (value === undefined || value === null || value === "") return fallback;
  const parsed = Number.parseInt(String(value), 10);
  return Number.isInteger(parsed) && parsed > 0 ? parsed : fallback;
}

function sha256(value) {
  return createHash("sha256").update(String(value), "utf8").digest();
}

function createAuthChecker(token) {
  const expectedDigest = sha256(token);
  return (authHeader) => {
    if (typeof authHeader !== "string") return false;
    const match = /^Bearer\s+(.+)$/i.exec(authHeader.trim());
    if (!match || !match[1]) return false;
    return timingSafeEqual(sha256(match[1]), expectedDigest);
  };
}

function sendJson(res, status, payload, extraHeaders = {}) {
  if (res.writableEnded) return;
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    ...extraHeaders,
  });
  res.end(body);
}

function sendError(res, status, message, type = "invalid_request_error", extraHeaders = {}) {
  sendJson(res, status, { error: { message, type } }, extraHeaders);
}

function readRequestBody(req, maxBytes) {
  return new Promise((resolveBody, rejectBody) => {
    const contentLengthHeader = req.headers["content-length"];
    if (contentLengthHeader !== undefined) {
      const declared = Number.parseInt(String(contentLengthHeader), 10);
      if (Number.isFinite(declared) && declared > maxBytes) {
        req.resume();
        rejectBody(
          new BridgeRequestError(`Request body exceeds ${Math.round(maxBytes / (1024 * 1024)) || 1} MB limit.`, {
            status: 413,
          }),
        );
        return;
      }
    }

    const chunks = [];
    let total = 0;
    let settled = false;

    const fail = (error) => {
      if (settled) return;
      settled = true;
      rejectBody(error);
    };

    req.on("data", (chunk) => {
      if (settled) return;
      total += chunk.length;
      if (total > maxBytes) {
        fail(
          new BridgeRequestError(`Request body exceeds ${Math.round(maxBytes / (1024 * 1024)) || 1} MB limit.`, {
            status: 413,
          }),
        );
        req.resume();
        return;
      }
      chunks.push(chunk);
    });

    req.on("end", () => {
      if (settled) return;
      settled = true;
      resolveBody(Buffer.concat(chunks).toString("utf8"));
    });

    req.on("error", fail);
    req.on("aborted", () => {
      fail(new BridgeRequestError("Request stream aborted.", { status: 400 }));
    });
  });
}

function normalizePathname(rawUrl) {
  try {
    const url = new URL(rawUrl ?? "/", "http://127.0.0.1");
    return url.pathname.replace(/\/+$/, "") || "/";
  } catch {
    return "/";
  }
}

/**
 * Create an in-process or standalone Poki AGY Bridge HTTP server.
 */
export function createBridgeServer(options = {}) {
  const token = typeof options.token === "string" ? options.token : "";
  if (token.length < MIN_TOKEN_LENGTH) {
    throw new Error(`AGY_BRIDGE_TOKEN must be at least ${MIN_TOKEN_LENGTH} characters long.`);
  }

  const host = options.host || DEFAULT_HOST;
  const port =
    Number.isInteger(options.port) && options.port >= 0 ? options.port : DEFAULT_PORT;
  const agyBin = options.agyBin || "agy";
  const concurrency = parsePositiveInt(options.concurrency, DEFAULT_CONCURRENCY);
  const timeoutMs = parsePositiveInt(options.timeoutMs, DEFAULT_TIMEOUT_MS);
  const workdir = options.workdir || join(tmpdir(), "poki-agy-bridge");
  const maxImages =
    Number.isInteger(options.maxImages) && options.maxImages >= 0
      ? options.maxImages
      : MAX_BRIDGE_IMAGES;
  const maxBodyBytes = parsePositiveInt(options.maxBodyBytes, DEFAULT_MAX_BODY_BYTES);
  const effort = options.effort || null;
  const keepAliveMs = parsePositiveInt(options.keepAliveMs, DEFAULT_KEEP_ALIVE_MS);
  const logger = options.logger ?? console;
  const secrets = [token, ...(Array.isArray(options.secrets) ? options.secrets : [])];

  const isAuthorized = createAuthChecker(token);
  const limit = createLimiter(concurrency);

  const ownsRunner = typeof options.runner !== "function";
  // "acp" keeps one agy process running. "cli" starts agy for every request, as AGY_EFFORT needs; that
  // agy loads the owner's own MCP servers and tools.
  const engine = options.engine || (effort ? "cli" : "acp");
  if (engine !== "acp" && engine !== "cli") {
    throw new Error(`Invalid AGY_BRIDGE_ENGINE "${engine}". Expected acp or cli.`);
  }
  if (engine === "acp" && effort) {
    throw new Error("AGY_EFFORT needs AGY_BRIDGE_ENGINE=cli; with acp, pick the effort in the model ID.");
  }
  let runnerInstance = null;
  if (ownsRunner && engine === "acp") {
    runnerInstance = createAcpEngine({ agyBin, workdir, timeoutMs, secrets, logger, ...options.acp });
  } else if (ownsRunner) {
    runnerInstance = createAgyRunner({
      agyBin,
      workdir,
      timeoutMs,
      effort,
      secrets,
      logger,
      enablePeriodicSweep: options.enablePeriodicSweep,
      staleTempMs: options.staleTempMs,
      sweepIntervalMs: options.sweepIntervalMs,
    });
  }
  const runRequest = ownsRunner ? (req, runOpts) => runnerInstance.run(req, runOpts) : options.runner;

  const modelRegistry =
    options.modelRegistry ??
    createModelRegistry({
      agyBin,
      ttlMs: options.modelsTtlMs ?? DEFAULT_MODELS_TTL_MS,
      fetchModels: options.fetchModels,
    });

  const server = createServer(async (req, res) => {
    const method = (req.method ?? "GET").toUpperCase();
    const pathname = normalizePathname(req.url);

    // 1. Health check (unauthenticated, no secrets)
    if (pathname === "/health") {
      if (method !== "GET") {
        return sendError(res, 405, "Method not allowed.", "invalid_request_error");
      }
      return sendJson(res, 200, { ok: true, service: "poki-agy-bridge" });
    }

    // 2. Route recognition
    const isModelsRoute = pathname === "/v1/models" || pathname === "/models";
    const isResponsesRoute = pathname === "/v1/responses" || pathname === "/responses";
    const isCompletionsRoute =
      pathname === "/v1/chat/completions" || pathname === "/chat/completions";

    if (!isModelsRoute && !isResponsesRoute && !isCompletionsRoute) {
      return sendError(res, 404, "Not found.", "invalid_request_error");
    }

    // 3. Bearer authentication for all API routes
    if (!isAuthorized(req.headers.authorization)) {
      return sendError(res, 401, "Unauthorized.", "authentication_error", {
        "WWW-Authenticate": "Bearer",
      });
    }

    // 4. GET /v1/models
    if (isModelsRoute) {
      if (method !== "GET") {
        return sendError(res, 405, "Method not allowed.", "invalid_request_error");
      }
      try {
        const { payload } = await modelRegistry.getOpenAIModelList();
        return sendJson(res, 200, payload);
      } catch (error) {
        const message = redactSecrets(error?.message ?? error, secrets).slice(0, 300);
        return sendError(res, 502, message || "Failed to list models.", "upstream_error");
      }
    }

    // 5. POST /v1/responses -> 404 so Poki iOS Automatic mode falls back immediately
    if (isResponsesRoute) {
      if (method !== "POST") {
        return sendError(res, 405, "Method not allowed.", "invalid_request_error");
      }
      return sendError(
        res,
        404,
        "Responses API is not supported; use /v1/chat/completions.",
        "invalid_request_error",
      );
    }

    // 6. POST /v1/chat/completions
    if (method !== "POST") {
      return sendError(res, 405, "Method not allowed.", "invalid_request_error");
    }

    const startedAt = Date.now();
    let rawBody;
    try {
      rawBody = await readRequestBody(req, maxBodyBytes);
    } catch (error) {
      const status = error instanceof BridgeRequestError ? error.status : 400;
      const message = redactSecrets(error?.message ?? error, secrets).slice(0, 300);
      return sendError(
        res,
        status,
        message,
        "invalid_request_error",
        status === 413 ? { Connection: "close" } : {},
      );
    }

    let jsonBody;
    try {
      jsonBody = JSON.parse(rawBody);
    } catch {
      return sendError(res, 400, "Request body must be valid JSON.", "invalid_request_error");
    }

    let parsedRequest;
    try {
      parsedRequest = parseChatCompletionRequest(jsonBody, { maxImages });
    } catch (error) {
      const status = error instanceof BridgeRequestError ? error.status : 400;
      const message = redactSecrets(error?.message ?? error, secrets).slice(0, 300);
      return sendError(
        res,
        status,
        message,
        "invalid_request_error",
        status === 413 ? { Connection: "close" } : {},
      );
    }

    const abortController = new AbortController();
    const onClose = () => {
      if (!res.writableEnded) {
        abortController.abort();
        if (typeof logger?.error === "function") {
          logger.error(
            `${new Date().toISOString()} abort client-closed model=${parsedRequest.model} ${Date.now() - startedAt}ms`,
          );
        }
      }
    };
    res.on("close", onClose);

    // A streaming client gets its headers at once and an SSE comment every few seconds while agy works
    // (and while the request waits for a free slot): clients drop a stream that stays silent for their
    // idle timeout (60 s in Poki's OpenAI client), and agy on a high-effort model often takes longer.
    let keepAlive = null;
    if (parsedRequest.stream) {
      res.writeHead(200, {
        "Content-Type": "text/event-stream; charset=utf-8",
        "Cache-Control": "no-cache, no-transform",
        Connection: "keep-alive",
        "X-Accel-Buffering": "no",
      });
      res.write(": keep-alive\n\n");
      keepAlive = setInterval(() => {
        if (!res.writableEnded && !res.destroyed) res.write(": keep-alive\n\n");
      }, keepAliveMs);
      keepAlive.unref?.();
    }

    const streamId = `chatcmpl-${randomUUID().replace(/-/g, "").slice(0, 24)}`;
    const created = Math.floor(startedAt / 1000);
    let streamedText = "";
    let firstTextMs = null;
    const onText = (delta) => {
      firstTextMs ??= Date.now() - startedAt;
      if (!parsedRequest.stream || res.writableEnded || res.destroyed) return;
      const frame = toChatCompletionTextFrame(parsedRequest.model, delta, {
        id: streamId,
        created,
        first: streamedText === "",
      });
      streamedText += delta;
      res.write(`data: ${JSON.stringify(frame)}\n\n`);
    };

    try {
      const parsedOutput = await limit(async () => {
        const rawOutput = await runRequest(parsedRequest, {
          signal: abortController.signal,
          onText,
        });
        if (Array.isArray(rawOutput?.toolCalls)) return rawOutput;
        const stdout = typeof rawOutput === "string" ? rawOutput : rawOutput?.stdout;
        return parseAgyOutput(stdout, parsedRequest);
      });

      if (res.writableEnded || res.destroyed) return;

      const elapsedMs = Date.now() - startedAt;
      if (typeof logger?.info === "function") {
        logger.info(
          `${new Date().toISOString()} ok model=${parsedRequest.model} stream=${parsedRequest.stream} ` +
            `tools=${parsedOutput.toolCalls.length} images=${parsedRequest.images.length} ` +
            `${elapsedMs}ms first=${firstTextMs ?? elapsedMs}ms in=${parsedOutput.usage.prompt_tokens} out=${parsedOutput.usage.completion_tokens}`,
        );
      }

      if (parsedRequest.stream) {
        const frames = toChatCompletionStreamFrames(parsedRequest.model, parsedOutput, {
          includeUsage: parsedRequest.includeUsage,
          id: streamId,
          created,
          streamedText,
        });
        res.end(formatSSEStream(frames));
        return;
      }

      const completion = toChatCompletionResponse(parsedRequest.model, parsedOutput);
      return sendJson(res, 200, completion);
    } catch (error) {
      if (res.writableEnded || res.destroyed) return;
      const isClientErr = error instanceof BridgeRequestError;
      const status = isClientErr
        ? error.status
        : error instanceof BridgeUpstreamError
          ? error.status
          : 502;
      const type = isClientErr ? error.type : "upstream_error";
      const message = redactSecrets(error?.message ?? error, secrets).slice(0, 400) || "Bridge request failed.";
      const elapsedMs = Date.now() - startedAt;
      if (typeof logger?.error === "function") {
        logger.error(
          `${new Date().toISOString()} fail status=${status} model=${parsedRequest.model} ${elapsedMs}ms ${message}`,
        );
      }
      if (res.headersSent) {
        // The stream already started with 200: report the failure as an OpenAI-style error event.
        res.end(`data: ${JSON.stringify({ error: { message, type, code: status } })}\n\n`);
        return;
      }
      return sendError(res, status, message, type);
    } finally {
      if (keepAlive) clearInterval(keepAlive);
      res.off("close", onClose);
    }
  });

  server.requestTimeout = Math.max(300_000, timeoutMs + 60_000);
  server.headersTimeout = 60_000;

  let cleanedUp = false;
  const cleanup = () => {
    if (cleanedUp) return;
    cleanedUp = true;
    return runnerInstance?.stop();
  };
  server.on("close", cleanup);

  function listen(listenPort = port, listenHost = host) {
    // Start agy now, so the first request does not wait for it.
    runnerInstance?.warm?.()?.catch((error) => {
      logger?.error?.(
        `${new Date().toISOString()} agy did not start: ${redactSecrets(error.message, secrets)}`,
      );
    });
    return new Promise((resolveListen, rejectListen) => {
      const onError = (error) => {
        server.off("listening", onListening);
        rejectListen(error);
      };
      const onListening = () => {
        server.off("error", onError);
        const addr = server.address();
        const boundHost =
          typeof addr === "object" && addr ? addr.address : listenHost;
        const boundPort =
          typeof addr === "object" && addr ? addr.port : listenPort;
        const formattedHost = boundHost.includes(":") ? `[${boundHost}]` : boundHost;
        resolveListen({
          host: boundHost,
          port: boundPort,
          url: `http://${formattedHost}:${boundPort}`,
        });
      };
      server.once("error", onError);
      server.once("listening", onListening);
      server.listen(listenPort, listenHost);
    });
  }

  function close() {
    const stopped = cleanup();
    return new Promise((resolveClose) => {
      if (!server.listening) {
        resolveClose(stopped);
        return;
      }
      server.close(() => resolveClose(stopped));
      if (typeof server.closeIdleConnections === "function") {
        server.closeIdleConnections();
      }
    });
  }

  return {
    server,
    workdir,
    limit,
    modelRegistry,
    listen,
    close,
    cleanup,
  };
}

export function configFromEnv(env = process.env) {
  return {
    token: env.AGY_BRIDGE_TOKEN ?? "",
    host: env.AGY_BRIDGE_HOST || DEFAULT_HOST,
    port: parseNonNegativeInt(env.AGY_BRIDGE_PORT, DEFAULT_PORT, 65535),
    agyBin: env.AGY_BIN || "agy",
    concurrency: parsePositiveInt(env.AGY_BRIDGE_CONCURRENCY, DEFAULT_CONCURRENCY),
    timeoutMs: parsePositiveInt(env.AGY_TIMEOUT_MS, DEFAULT_TIMEOUT_MS),
    workdir: env.AGY_BRIDGE_WORKDIR || join(tmpdir(), "poki-agy-bridge"),
    maxImages: parseNonNegativeInt(env.AGY_BRIDGE_MAX_IMAGES, MAX_BRIDGE_IMAGES),
    effort: env.AGY_EFFORT || null,
    engine: env.AGY_BRIDGE_ENGINE || null,
    keepAliveMs: parsePositiveInt(env.AGY_BRIDGE_KEEPALIVE_MS, DEFAULT_KEEP_ALIVE_MS),
  };
}

function isMainModule() {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(fileURLToPath(import.meta.url)) === realpathSync(resolve(process.argv[1]));
  } catch {
    return false;
  }
}

if (isMainModule()) {
  const config = configFromEnv(process.env);
  if (config.token.length < MIN_TOKEN_LENGTH) {
    console.error(
      `AGY_BRIDGE_TOKEN is required and must be at least ${MIN_TOKEN_LENGTH} characters long.`,
    );
    process.exit(1);
  }

  const bridge = createBridgeServer(config);
  let shuttingDown = false;

  const shutdown = (signal) => {
    if (shuttingDown) return;
    shuttingDown = true;
    console.log(`${new Date().toISOString()} received ${signal}, shutting down...`);
    bridge.close().then(() => {
      process.exit(0);
    });
  };

  process.on("SIGINT", () => shutdown("SIGINT"));
  process.on("SIGTERM", () => shutdown("SIGTERM"));

  bridge
    .listen(config.port, config.host)
    .then(({ url }) => {
      console.log(
        `poki-agy-bridge listening on ${url} (concurrency=${config.concurrency}, timeoutMs=${config.timeoutMs}, workdir=${bridge.workdir})`,
      );
    })
    .catch((error) => {
      console.error(`Failed to start poki-agy-bridge: ${error.message}`);
      bridge.cleanup();
      process.exit(1);
    });
}
