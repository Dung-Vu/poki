import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import {
  BridgeUpstreamError,
  buildTextTranscript,
  createTextStreamFilter,
  parseTextCompletion,
  redactSecrets,
} from "./protocol.mjs";

export const AGENT_NAME = "poki-bridge";
/** An idle agy process is replaced after this long, so it picks up a new sign-in or agy version. */
export const DEFAULT_MAX_AGE_MS = 60 * 60 * 1000;
export const DEFAULT_MAINTENANCE_MS = 30_000;
const START_TIMEOUT_MS = 30_000;
const HOME_PATTERN = /^acp-(\d+)-[0-9a-f-]{36}$/;

// No default prompt and no tools: the model only answers. Together with the separate --gemini-dir (no
// MCP servers, hooks or skills of the owner) text on the phone's screen cannot reach a tool on the Mac.
const AGENT_FILE = `---
name: ${AGENT_NAME}
description: Stateless chat model behind the Poki AGY Bridge.
excludeDefaultComponents: true
subagent: false
mainAgent: true
---
You are the assistant model behind an API. Follow the instructions and the conversation in the user message, and write only the assistant's next reply.
`;

function isAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
}

/** Remove the private homes left by bridge processes that no longer run. */
export function cleanupStaleHomes(workdir) {
  let entries = [];
  try {
    entries = readdirSync(workdir);
  } catch {
    return 0;
  }
  let removed = 0;
  for (const entry of entries) {
    const match = HOME_PATTERN.exec(entry);
    if (!match || isAlive(Number(match[1]))) continue;
    rmSync(join(workdir, entry), { recursive: true, force: true });
    removed += 1;
  }
  return removed;
}

/** One `agy acp` child process speaking newline-delimited JSON-RPC, with its own throwaway home. */
class AcpProcess {
  constructor({ agyBin, workdir, startTimeoutMs }) {
    this.startedAt = Date.now();
    this.active = 0;
    this.retired = false;
    this.dead = false;
    this.nextId = 0;
    this.pending = new Map();
    this.listeners = new Map();
    this.stderrTail = "";
    this.spare = null;

    this.home = join(workdir, `acp-${process.pid}-${randomUUID()}`);
    this.cwd = join(this.home, "ws");
    const agents = join(this.cwd, ".agents", "agents");
    const geminiDir = join(this.home, "gemini");
    mkdirSync(this.home, { recursive: true, mode: 0o700 });
    mkdirSync(agents, { recursive: true });
    mkdirSync(geminiDir);
    writeFileSync(join(agents, `${AGENT_NAME}.md`), AGENT_FILE);

    this.child = spawn(
      agyBin,
      [
        "acp",
        "--sandbox",
        "--agent",
        AGENT_NAME,
        "--gemini-dir",
        geminiDir,
        "--include-default-customizations=false",
      ],
      { cwd: this.cwd, stdio: ["pipe", "pipe", "pipe"] },
    );
    this.exited = new Promise((resolve) => {
      const onEnd = (detail) => {
        if (!this.dead) {
          this.dead = true;
          const reason = this.stderrTail.trim().slice(-300) || detail;
          const error = new BridgeUpstreamError(`agy acp stopped: ${reason}`);
          for (const { reject } of this.pending.values()) reject(error);
          this.pending.clear();
        }
        rmSync(this.home, { recursive: true, force: true, maxRetries: 3 });
        resolve();
      };
      this.child.once("error", (error) => onEnd(error.message));
      this.child.once("close", (code, signal) => onEnd(`exit ${code ?? signal}`));
    });
    this.child.stdin.on("error", () => {}); // The close event reports the failure.
    this.child.stderr.setEncoding("utf8");
    this.child.stderr.on("data", (chunk) => {
      this.stderrTail = (this.stderrTail + chunk).slice(-2_000);
    });
    createInterface({ input: this.child.stdout, crlfDelay: Infinity }).on("line", (line) =>
      this.#receive(line),
    );

    const startTimer = setTimeout(() => this.kill(), startTimeoutMs);
    this.ready = this.request("initialize", { protocolVersion: 1, clientCapabilities: {} })
      .then(() => {
        this.spare = this.#newSession();
        return this.spare;
      })
      .finally(() => clearTimeout(startTimer));
    this.ready.catch(() => {});
  }

  #receive(line) {
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      return;
    }
    if (message.method === "session/update") {
      this.listeners.get(message.params?.sessionId)?.(message.params.update ?? {});
      return;
    }
    if (message.method && message.id !== undefined) {
      // agy asks for a permission or a client feature: the bridge grants neither.
      this.#send(
        message.method === "session/request_permission"
          ? { id: message.id, result: { outcome: { outcome: "cancelled" } } }
          : { id: message.id, error: { code: -32601, message: "Not supported." } },
      );
      return;
    }
    const waiter = this.pending.get(message.id);
    if (!waiter) return;
    this.pending.delete(message.id);
    if (message.error) {
      waiter.reject(new BridgeUpstreamError(`agy: ${message.error.message ?? "request failed"}`));
    } else {
      waiter.resolve(message.result ?? {});
    }
  }

  #send(message) {
    if (!this.dead) this.child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
  }

  request(method, params) {
    if (this.dead) return Promise.reject(new BridgeUpstreamError("agy acp is not running."));
    this.nextId += 1;
    const id = this.nextId;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.#send({ id, method, params });
    });
  }

  notify(method, params) {
    this.#send({ method, params });
  }

  #newSession() {
    const session = this.request("session/new", { cwd: this.cwd, mcpServers: [] }).then(
      (result) => result.sessionId,
    );
    session.catch(() => {});
    return session;
  }

  /** An unused session, opened ahead of time when possible. The next one is opened right away. */
  async takeSession() {
    await this.ready;
    const session = this.spare ?? this.#newSession();
    this.spare = this.#newSession();
    return session;
  }

  kill() {
    if (this.dead) return;
    this.child.kill("SIGTERM");
    setTimeout(() => {
      if (!this.dead) this.child.kill("SIGKILL");
    }, 3_000).unref();
  }

  /** Take no new requests, and stop once the running ones end. */
  retire() {
    this.retired = true;
    if (this.active === 0) this.kill();
  }
}

function promptBlocks(request) {
  const blocks = [{ type: "text", text: buildTextTranscript(request) }];
  for (const image of request.images) {
    blocks.push(
      { type: "text", text: `${image.filename}:` },
      { type: "image", mimeType: image.mimeType, data: image.data.toString("base64") },
    );
  }
  return blocks;
}

function mapUsage(raw = {}) {
  const cached = raw.cachedReadTokens ?? 0;
  const prompt = (raw.inputTokens ?? 0) + cached;
  const completion = raw.outputTokens ?? 0;
  return {
    prompt_tokens: prompt,
    completion_tokens: completion,
    total_tokens: prompt + completion,
    prompt_tokens_details: { cached_tokens: cached },
    completion_tokens_details: { reasoning_tokens: raw.thoughtTokens ?? 0 },
  };
}

/**
 * Runs requests on one long-lived `agy acp` process. A request gets a fresh session, so nothing is
 * shared between requests, but it pays neither agy's start-up nor a file-reading round trip.
 */
export function createAcpEngine(options = {}) {
  const agyBin = options.agyBin || "agy";
  const workdir = options.workdir || join(tmpdir(), "poki-agy-bridge");
  const timeoutMs = options.timeoutMs;
  const maxAgeMs = options.maxAgeMs ?? DEFAULT_MAX_AGE_MS;
  const maintenanceMs = options.maintenanceMs ?? DEFAULT_MAINTENANCE_MS;
  const startTimeoutMs = options.startTimeoutMs ?? START_TIMEOUT_MS;
  const secrets = options.secrets ?? [];
  const logger = options.logger ?? console;
  const processes = new Set();
  let current = null;
  let stopped = false;
  let lastTick = Date.now();

  mkdirSync(workdir, { recursive: true, mode: 0o700 });
  cleanupStaleHomes(workdir);

  function start() {
    const proc = new AcpProcess({ agyBin, workdir, startTimeoutMs });
    processes.add(proc);
    proc.exited.then(() => {
      processes.delete(proc);
      if (current === proc) current = null;
    });
    return proc;
  }

  /** Swap in a new process; the old one finishes what it is running. */
  function replace() {
    const old = current;
    current = start();
    old?.retire();
  }

  // Timers stop while the Mac sleeps, and agy's connections do not survive it.
  const slept = () => Date.now() - lastTick > maintenanceMs + 60_000;

  const maintenance = setInterval(() => {
    const wasAsleep = slept();
    lastTick = Date.now();
    if (current && (wasAsleep || (current.active === 0 && Date.now() - current.startedAt > maxAgeMs))) {
      replace();
    }
  }, maintenanceMs);
  maintenance.unref();

  function acquire() {
    if (stopped) throw new BridgeUpstreamError("The bridge is shutting down.");
    if (slept()) {
      lastTick = Date.now();
      if (current) replace();
    }
    if (!current || current.dead || current.retired) current = start();
    return current;
  }

  async function attempt(proc, request, { signal, onText }, progress) {
    proc.active += 1;
    let sessionId = null;
    let timer = null;
    let onAbort = null;
    const interrupted = new Promise((_, reject) => {
      const interrupt = (message, status) => {
        progress.final = true;
        if (sessionId) proc.notify("session/cancel", { sessionId });
        reject(new BridgeUpstreamError(message, { status }));
      };
      onAbort = () => interrupt("The client closed the request.", 499);
      if (signal?.aborted) onAbort();
      else signal?.addEventListener("abort", onAbort, { once: true });
      timer = setTimeout(() => {
        interrupt(`agy did not finish within ${Math.round(timeoutMs / 1000)} s.`, 504);
        proc.retire();
      }, timeoutMs);
    });
    interrupted.catch(() => {});

    const prompt = async (blocks, onChunk) => {
      if (progress.final) throw new BridgeUpstreamError("The request already ended.");
      let text = "";
      proc.listeners.set(sessionId, (update) => {
        if (update.sessionUpdate !== "agent_message_chunk" || update.content?.type !== "text") return;
        text += update.content.text ?? "";
        onChunk?.(text);
      });
      const result = await proc.request("session/prompt", { sessionId, prompt: blocks });
      return { text, result };
    };

    const work = async () => {
      sessionId = await proc.takeSession();
      // Never go on after a refused model: agy would answer with its own default one.
      await proc.request("session/set_model", { sessionId, modelId: request.model });
      const filter = createTextStreamFilter(request);
      const { text, result } = await prompt(promptBlocks(request), (soFar) => {
        const delta = filter(soFar);
        if (!delta || progress.final) return;
        progress.text += delta;
        onText?.(delta);
      });
      const usage = mapUsage(result.usage);
      if (result.stopReason !== "end_turn" && result.stopReason !== "max_tokens") {
        throw new BridgeUpstreamError(`agy stopped early (${result.stopReason ?? "unknown"}).`);
      }
      const truncated = result.stopReason === "max_tokens";
      try {
        return { ...parseTextCompletion(text, request, { truncated }), usage };
      } catch (error) {
        if (error.code !== "bad_tool_calls" || truncated) throw error;
        const retry = await prompt([
          {
            type: "text",
            text: `Your tool calls were rejected: ${error.message} Send only the corrected <tool_calls> block.`,
          },
        ]);
        const fixed = parseTextCompletion(retry.text, request);
        const retryUsage = mapUsage(retry.result.usage);
        for (const key of ["prompt_tokens", "completion_tokens", "total_tokens"]) {
          usage[key] += retryUsage[key];
        }
        if (fixed.toolCalls.length === 0) throw error;
        return { ...fixed, content: error.content || null, usage };
      }
    };

    try {
      return await Promise.race([work(), interrupted]);
    } finally {
      clearTimeout(timer);
      signal?.removeEventListener("abort", onAbort);
      if (sessionId) {
        proc.listeners.delete(sessionId);
        proc.request("session/close", { sessionId }).catch(() => {});
      }
      proc.active -= 1;
      if (proc.retired && proc.active === 0) proc.kill();
    }
  }

  async function run(request, runOptions = {}) {
    for (let tries = 1; ; tries += 1) {
      const progress = { text: "", final: false };
      const proc = acquire();
      try {
        return await attempt(proc, request, runOptions, progress);
      } catch (error) {
        const message = redactSecrets(error?.message ?? error, secrets).slice(0, 400);
        // A new process reads the sign-in again, so one retry covers a switched account, a used-up
        // quota, a dropped connection and a crash. Text the client already has cannot be taken back.
        if (tries > 1 || progress.final || progress.text || stopped) {
          throw new BridgeUpstreamError(message, { status: error?.status });
        }
        logger.error?.(`${new Date().toISOString()} retry on a new agy process: ${message}`);
        proc.retire();
      }
    }
  }

  function warm() {
    if (!stopped && !current) current = start();
    return current?.ready;
  }

  function stop() {
    stopped = true;
    clearInterval(maintenance);
    for (const proc of processes) proc.kill();
    return Promise.all([...processes].map((proc) => proc.exited));
  }

  return { workdir, run, warm, stop };
}
