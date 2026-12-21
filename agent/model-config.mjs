export const DEFAULT_OPENAI_MODEL = 'gpt-6.1-terra';
export const DEFAULT_GEMINI_MODEL = 'gemini-3.8-flash';

const OFFICIAL_GEMINI_URLS = new Set([
  'https://generativelanguage.googleapis.com/v1beta',
  'https://generativelanguage.googleapis.com/v1beta/',
  'https://generativelanguage.googleapis.com/v1',
  'https://generativelanguage.googleapis.com/v1/',
  'https://generativelanguage.googleapis.com/v1alpha',
  'https://generativelanguage.googleapis.com/v1alpha/',
]);

function isLoopbackHttp(url) {
  return url.protocol === 'http:' && ['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname);
}

export function geminiApiKey(env = process.env) {
  return env.GEMINI_API_KEY?.trim() || env.GOOGLE_API_KEY?.trim() || '';
}

export function modelConfig(options = {}) {
  const auth = options.auth ?? process.env.POKI_AGENT_AUTH
    ?? (process.env.OPENAI_API_KEY?.trim() ? 'api-key' : geminiApiKey() ? 'gemini' : 'chatgpt');
  if (!['api-key', 'chatgpt', 'gemini'].includes(auth)) {
    throw new Error('Set POKI_AGENT_AUTH to api-key, chatgpt, or gemini.');
  }
  const model = options.model ?? process.env.POKI_AGENT_MODEL
    ?? (auth === 'gemini' ? DEFAULT_GEMINI_MODEL : DEFAULT_OPENAI_MODEL);
  if (!model) {
    throw new Error(auth === 'gemini'
      ? 'Set POKI_AGENT_MODEL or pass --model with a Gemini model.'
      : 'Set POKI_AGENT_MODEL or pass --model with an OpenAI model available to your account.');
  }
  const rawServiceTier = options.serviceTier ?? process.env.POKI_AGENT_SERVICE_TIER;
  if (rawServiceTier !== undefined && !['default', 'auto', 'fast', 'priority', 'flex', 'ultrafast'].includes(rawServiceTier)) {
    throw new Error('Invalid service tier. Set POKI_AGENT_SERVICE_TIER=default for the standard tier.');
  }
  const serviceTier = auth === 'gemini' ? undefined : (rawServiceTier ?? 'priority');
  const openaiBaseUrl = process.env.OPENAI_BASE_URL;
  if (openaiBaseUrl) {
    let url;
    try { url = new URL(openaiBaseUrl); }
    catch { throw new Error('OPENAI_BASE_URL must be the OpenAI API or a local development server, and requires api-key mode.'); }
    if (auth !== 'api-key' || url.username || url.password || url.search || url.hash ||
        !(url.href === 'https://api.openai.com/v1' || url.href === 'https://api.openai.com/v1/' || isLoopbackHttp(url))) {
      throw new Error('OPENAI_BASE_URL must be the OpenAI API or a local development server, and requires api-key mode.');
    }
  }
  const geminiBaseUrl = process.env.GEMINI_BASE_URL;
  if (geminiBaseUrl) {
    let url;
    try { url = new URL(geminiBaseUrl); }
    catch { throw new Error('GEMINI_BASE_URL must be the Gemini API or a local development server, and requires gemini mode.'); }
    if (auth !== 'gemini' || url.username || url.password || url.search || url.hash ||
        !(OFFICIAL_GEMINI_URLS.has(url.href) || isLoopbackHttp(url))) {
      throw new Error('GEMINI_BASE_URL must be the Gemini API or a local development server, and requires gemini mode.');
    }
  }
  const baseUrl = auth === 'gemini' ? geminiBaseUrl : openaiBaseUrl;
  return { auth, model, serviceTier, baseUrl };
}

export function safeModelError(error) {
  const message = String(error?.message ?? error ?? 'Model request failed');
  const secrets = [...new Set([
    process.env.OPENAI_API_KEY,
    process.env.GEMINI_API_KEY,
    process.env.GOOGLE_API_KEY,
    process.env.POKI_IPHONE_PASSCODE,
  ].flatMap(value => {
    if (!value) return [];
    const trimmed = value.trim();
    return [value, trimmed, encodeURIComponent(value), trimmed ? encodeURIComponent(trimmed) : ''].filter(Boolean);
  }))].sort((a, b) => b.length - a.length);
  return secrets.reduce((text, secret) => text.replaceAll(secret, '[redacted]'), message);
}
