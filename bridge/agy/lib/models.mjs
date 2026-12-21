import { execFile } from "node:child_process";

export const MODEL_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$/;
export const DEFAULT_MODELS_TTL_MS = 5 * 60 * 1000;
export const DEFAULT_MODELS_TIMEOUT_MS = 15_000;

export const FALLBACK_MODELS = Object.freeze([
  Object.freeze({ id: "gemini-4-hydrogen-low", name: "Gemini Hydrogen (Low)" }),
  Object.freeze({ id: "gemini-4-hydrogen-medium", name: "Gemini Hydrogen (Medium)" }),
  Object.freeze({ id: "gemini-4-hydrogen-high", name: "Gemini Hydrogen (High)" }),
  Object.freeze({ id: "gemini-4-carbon-low", name: "Gemini Carbon (Low)" }),
  Object.freeze({ id: "gemini-4-carbon-medium", name: "Gemini Carbon (Medium)" }),
  Object.freeze({ id: "gemini-4-carbon-high", name: "Gemini Carbon (High)" }),
  Object.freeze({ id: "gemini-4-neon-low", name: "Gemini Neon (Low)" }),
  Object.freeze({ id: "gemini-4-neon-medium", name: "Gemini Neon (Medium)" }),
  Object.freeze({ id: "gemini-4-neon-high", name: "Gemini Neon (High)" }),
  Object.freeze({ id: "gemini-helium-low", name: "Gemini Helium (Low)" }),
  Object.freeze({ id: "gemini-helium-medium", name: "Gemini Helium (Medium)" }),
  Object.freeze({ id: "gemini-helium-high", name: "Gemini Helium (High)" }),
]);

const ANSI_PATTERN =
  // CSI sequences, OSC sequences, and 2-byte ESC sequences
  /\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\-_]/g;

const STATUS_LINE_PATTERN = /^(?:fetching|loading|error|warning|usage|available)\b/i;
const SPINNER_CHAR_PATTERN = /^[\u2800-\u28ff|/-\\]+$/;

export function isValidModelId(model) {
  return typeof model === "string" && MODEL_ID_PATTERN.test(model);
}

export function stripAnsi(text) {
  return String(text ?? "").replace(ANSI_PATTERN, "");
}

/**
 * Parse `agy models` stdout cleanly into deduplicated `{ id, name }` entries,
 * stripping ANSI escape sequences and carriage-return spinner frames.
 */
export function parseAgyModelsOutput(raw) {
  const cleaned = stripAnsi(raw);
  const models = [];
  const seen = new Set();

  for (const rawLine of cleaned.split("\n")) {
    // Discard spinner frames overwritten via carriage returns on the same line.
    const segments = rawLine
      .split("\r")
      .map((seg) => seg.trim())
      .filter((seg) => seg.length > 0);
    if (segments.length === 0) continue;

    const line = segments[segments.length - 1];
    if (!line || STATUS_LINE_PATTERN.test(line) || SPINNER_CHAR_PATTERN.test(line)) {
      continue;
    }

    let id = null;
    let name = null;

    // Tab-separated or multi-space column layout: `<id>\t<Display Name>` or `<id>   <Display Name>`.
    const columnMatch = /^([A-Za-z0-9][A-Za-z0-9._-]{0,80})(?:\t+|\s{2,})(.+)$/.exec(line);
    if (columnMatch) {
      id = columnMatch[1];
      name = columnMatch[2].trim();
    } else if (isValidModelId(line) && /[-._]/.test(line)) {
      // Bare model identifier on its own line (require separator char so plain words are ignored).
      id = line;
      name = line;
    }

    if (!id || !isValidModelId(id) || seen.has(id)) continue;
    seen.add(id);
    models.push({ id, name: name || id });
  }

  return models;
}

export function toOpenAIModelList(models, options = {}) {
  const created = Number.isInteger(options.created)
    ? options.created
    : Math.floor(Date.now() / 1000);
  const ownedBy = typeof options.ownedBy === "string" && options.ownedBy.length > 0
    ? options.ownedBy
    : "agy-bridge";

  return {
    object: "list",
    data: models.map((model) => ({
      id: model.id,
      object: "model",
      created,
      owned_by: ownedBy,
      ...(model.name ? { name: model.name } : {}),
    })),
  };
}

function defaultFetchModels(agyBin, timeoutMs) {
  return new Promise((resolve, reject) => {
    execFile(
      agyBin,
      ["models"],
      {
        timeout: timeoutMs,
        maxBuffer: 1024 * 1024,
        windowsHide: true,
      },
      (error, stdout) => {
        if (typeof stdout === "string" && stdout.trim().length > 0) {
          const parsed = parseAgyModelsOutput(stdout);
          if (parsed.length > 0) {
            resolve(parsed);
            return;
          }
        }
        reject(error ?? new Error("agy models returned no parseable models."));
      },
    );
  });
}

/**
 * Create a TTL-cached model registry backed by `agy models` with safe fallback.
 */
export function createModelRegistry(options = {}) {
  const agyBin = options.agyBin || "agy";
  const timeoutMs =
    Number.isFinite(options.timeoutMs) && options.timeoutMs > 0
      ? options.timeoutMs
      : DEFAULT_MODELS_TIMEOUT_MS;
  const ttlMs =
    Number.isFinite(options.ttlMs) && options.ttlMs >= 0
      ? options.ttlMs
      : DEFAULT_MODELS_TTL_MS;
  const fallbackModels =
    Array.isArray(options.fallbackModels) && options.fallbackModels.length > 0
      ? options.fallbackModels
      : FALLBACK_MODELS;
  const now = typeof options.now === "function" ? options.now : () => Date.now();
  const fetchModels =
    typeof options.fetchModels === "function"
      ? options.fetchModels
      : () => defaultFetchModels(agyBin, timeoutMs);

  let cachedModels = null;
  let cachedAt = 0;
  let inFlight = null;

  async function refresh() {
    if (!inFlight) {
      inFlight = Promise.resolve()
        .then(() => fetchModels())
        .then((result) => {
          const parsed =
            typeof result === "string"
              ? parseAgyModelsOutput(result)
              : Array.isArray(result)
                ? result
                    .filter((item) => item && isValidModelId(item.id))
                    .map((item) => ({ id: item.id, name: item.name || item.id }))
                : [];
          if (parsed.length === 0) {
            throw new Error("agy models returned an empty list.");
          }
          cachedModels = parsed;
          cachedAt = now();
          return { models: cachedModels, source: "live" };
        })
        .catch(() => {
          if (cachedModels && cachedModels.length > 0) {
            return { models: cachedModels, source: "stale-cache" };
          }
          return { models: fallbackModels.map((m) => ({ ...m })), source: "fallback" };
        })
        .finally(() => {
          inFlight = null;
        });
    }
    return inFlight;
  }

  async function listModels({ forceRefresh = false } = {}) {
    if (!forceRefresh && cachedModels && now() - cachedAt < ttlMs) {
      return { models: cachedModels, source: "cache" };
    }
    return refresh();
  }

  async function getOpenAIModelList(opts = {}) {
    const { models, source } = await listModels(opts);
    return {
      payload: toOpenAIModelList(models, { created: Math.floor(now() / 1000) }),
      source,
    };
  }

  function clearCache() {
    cachedModels = null;
    cachedAt = 0;
  }

  return {
    listModels,
    getOpenAIModelList,
    clearCache,
  };
}
