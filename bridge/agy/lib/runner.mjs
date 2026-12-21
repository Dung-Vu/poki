import { execFile } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdirSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  BridgeUpstreamError,
  buildAgyPrompt,
  isBridgeTempDirName,
  redactSecrets,
} from "./protocol.mjs";

export const DEFAULT_TIMEOUT_MS = 120_000;
export const DEFAULT_STALE_TEMP_MS = 60 * 60 * 1000;
export const DEFAULT_SWEEP_INTERVAL_MS = 30 * 60 * 1000;

const ALLOWED_EFFORTS = new Set(["none", "low", "medium", "high", "xhigh", "max"]);

export function isValidEffort(effort) {
  return typeof effort === "string" && ALLOWED_EFFORTS.has(effort);
}

/**
 * Remove stale `req-<uuid>` request subdirectories older than `maxAgeMs`.
 */
export function cleanupStaleRequestDirs(workdir, maxAgeMs = DEFAULT_STALE_TEMP_MS, now = Date.now) {
  let removed = 0;
  const cutoff = now() - maxAgeMs;
  try {
    for (const entry of readdirSync(workdir)) {
      if (!isBridgeTempDirName(entry)) continue;
      const fullPath = join(workdir, entry);
      try {
        const stats = statSync(fullPath);
        if (stats.isDirectory() && stats.mtimeMs < cutoff) {
          rmSync(fullPath, { recursive: true, force: true });
          removed += 1;
        }
      } catch {
        // Directory already removed or unreadable; ignore.
      }
    }
  } catch {
    // Workdir unavailable; ignore.
  }
  return removed;
}

/**
 * Build CLI arguments for spawning `agy` in non-interactive sandboxed print mode.
 */
export function buildAgyArgs({ model, timeoutMs, schemaPath = null, effort = null, prompt }) {
  const timeoutSec = Math.max(1, Math.ceil(timeoutMs / 1000));
  const args = [
    "--model",
    model,
    "--sandbox",
    "--disable-slash-commands",
    "--output-format",
    "json",
    "--print-timeout",
    `${timeoutSec}s`,
  ];
  if (schemaPath) {
    args.push("--json-schema", schemaPath);
  }
  if (effort) {
    args.push("--effort", effort);
  }
  args.push("-p", prompt);
  return args;
}

/**
 * Create an isolated per-request `agy` runner with automatic cleanup and stale temp sweep.
 */
export function createAgyRunner(options = {}) {
  const agyBin = options.agyBin || "agy";
  const workdir = options.workdir || join(tmpdir(), "poki-agy-bridge");
  const timeoutMs =
    Number.isFinite(options.timeoutMs) && options.timeoutMs > 0
      ? options.timeoutMs
      : DEFAULT_TIMEOUT_MS;
  const staleTempMs =
    Number.isFinite(options.staleTempMs) && options.staleTempMs >= 0
      ? options.staleTempMs
      : DEFAULT_STALE_TEMP_MS;
  const sweepIntervalMs =
    Number.isFinite(options.sweepIntervalMs) && options.sweepIntervalMs > 0
      ? options.sweepIntervalMs
      : DEFAULT_SWEEP_INTERVAL_MS;
  const effort = options.effort ? String(options.effort).trim().toLowerCase() : null;
  if (effort && !isValidEffort(effort)) {
    throw new Error(
      `Invalid AGY_EFFORT "${effort}". Expected one of: none, low, medium, high, xhigh, max.`,
    );
  }
  const secrets = Array.isArray(options.secrets) ? options.secrets : [];
  const logger = options.logger ?? console;
  const spawnExec = typeof options.execFile === "function" ? options.execFile : execFile;

  mkdirSync(workdir, { recursive: true, mode: 0o700 });

  const initialRemoved = cleanupStaleRequestDirs(workdir, staleTempMs);
  if (initialRemoved > 0 && typeof logger?.info === "function") {
    logger.info(
      `${new Date().toISOString()} cleanup removed ${initialRemoved} stale request dir(s) from ${workdir}`,
    );
  }

  let sweepTimer = null;
  if (options.enablePeriodicSweep !== false) {
    sweepTimer = setInterval(() => {
      const removed = cleanupStaleRequestDirs(workdir, staleTempMs);
      if (removed > 0 && typeof logger?.info === "function") {
        logger.info(
          `${new Date().toISOString()} cleanup removed ${removed} stale request dir(s) from ${workdir}`,
        );
      }
    }, sweepIntervalMs);
    sweepTimer.unref();
  }

  function run(request, runOptions = {}) {
    const reqDir = join(workdir, `req-${randomUUID()}`);
    mkdirSync(reqDir, { recursive: true, mode: 0o700 });

    return (async () => {
      const transcriptFile = "transcript.txt";
      writeFileSync(join(reqDir, transcriptFile), request.transcript, {
        encoding: "utf8",
        mode: 0o600,
      });

      const imageFiles = [];
      for (const img of request.images) {
        writeFileSync(join(reqDir, img.filename), img.data, { mode: 0o600 });
        imageFiles.push(img.filename);
      }

      let schemaPath = null;
      if (request.jsonSchema) {
        schemaPath = join(reqDir, "schema.json");
        writeFileSync(schemaPath, JSON.stringify(request.jsonSchema), {
          encoding: "utf8",
          mode: 0o600,
        });
      }

      const prompt = buildAgyPrompt({
        transcript: request.transcript,
        transcriptFile,
        imageFiles,
        useToolSchema: request.useToolSchema,
        responseFormat: request.responseFormat,
      });

      const args = buildAgyArgs({
        model: request.model,
        timeoutMs,
        schemaPath,
        effort,
        prompt,
      });

      return await new Promise((resolve, reject) => {
        spawnExec(
          agyBin,
          args,
          {
            cwd: reqDir,
            timeout: timeoutMs + 15_000,
            maxBuffer: 8 * 1024 * 1024,
            windowsHide: true,
            ...(runOptions.signal ? { signal: runOptions.signal } : {}),
          },
          (error, stdout, stderr) => {
            if (typeof stdout === "string" && stdout.includes("{")) {
              resolve({ stdout, stderr: String(stderr ?? "") });
              return;
            }
            const rawDetail =
              String(stderr ?? "").trim() ||
              String(error?.message ?? error ?? "agy exited without output.");
            reject(
              new BridgeUpstreamError(
                redactSecrets(rawDetail, secrets).slice(0, 400),
              ),
            );
          },
        );
      });
    })().finally(() => {
      try {
        rmSync(reqDir, { recursive: true, force: true });
      } catch {
        // Best-effort cleanup; periodic sweep handles stragglers.
      }
    });
  }

  function stop() {
    if (sweepTimer) {
      clearInterval(sweepTimer);
      sweepTimer = null;
    }
  }

  return {
    workdir,
    run,
    stop,
    cleanupStale: (maxAgeMs = staleTempMs) => cleanupStaleRequestDirs(workdir, maxAgeMs),
  };
}
