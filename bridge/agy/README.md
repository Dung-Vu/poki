# Poki AGY Bridge

Lightweight zero-dependency OpenAI-compatible HTTP bridge (`Node.js 24+`) that runs the local Antigravity CLI (`agy`) on your Mac so Poki on iPhone can use Gemini / Antigravity models directly over Wi-Fi or Tailscale.

## Features

- `GET /health` — unauthenticated liveness check (`{ "ok": true, "service": "poki-agy-bridge" }`).
- `GET /v1/models` — discovers live models from `agy models` (5-minute cache).
- `POST /v1/responses` — returns `404` so Poki's `Automatic` probe falls back to `/v1/chat/completions`.
- `POST /v1/chat/completions` — supports non-streaming JSON and SSE streaming (`stream: true`), multimodal screenshots (`user` and `tool` turns), and OpenAI function calling (`tools[]` / `tool_choice`) via `agy --sandbox --disable-slash-commands --json-schema`.

## Quick Start (macOS)

```sh
export AGY_BRIDGE_TOKEN="$(openssl rand -hex 24)"
export AGY_BRIDGE_HOST="0.0.0.0"   # required for iPhone over LAN / Tailscale
node bridge/agy/server.mjs
```

Default port is `8792` (override with `AGY_BRIDGE_PORT`).

## One-Tap iPhone Setup (`poki://agy-bridge`)

Once the bridge is running on your Mac:

```sh
node bridge/agy/print-link.mjs
```

Open the printed `poki://agy-bridge?...` link on your iPhone (or scan it as a QR code) and tap **Allow** in Poki. Poki saves the Mac `.local` primary address, Tailscale/LAN backup addresses, Keychain bearer token, and selects `gemini-4-hydrogen-low` as your active chat model automatically.

You can also add it manually in Poki under **Settings › Models › Add Provider › Custom Endpoint** (**API:** `Chat Completions`, **Address:** `http://<mac>.local:8792/v1` or `http://<tailscale-ip>:8792/v1`, **Key:** your `AGY_BRIDGE_TOKEN`).

## Environment Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `AGY_BRIDGE_TOKEN` | *(required, ≥ 16 chars)* | Bearer token verified with `timingSafeEqual`. |
| `AGY_BRIDGE_HOST` | `127.0.0.1` | Bind address (`0.0.0.0` for LAN / Tailscale). |
| `AGY_BRIDGE_PORT` | `8792` | HTTP port. |
| `AGY_BIN` | `agy` | Path to the `agy` CLI binary. |
| `AGY_BRIDGE_CONCURRENCY` | `2` | Max concurrent `agy` runs. |
| `AGY_TIMEOUT_MS` | `120000` | Per-turn timeout in ms. |
| `AGY_BRIDGE_EFFORT` | *(unset)* | Optional `--effort` (`none`, `low`, `medium`, `high`, `xhigh`, `max`). |
| `AGY_BRIDGE_MAX_IMAGES` | `12` | Max base64 images accepted per request. |

## Tests

```sh
node --test bridge/agy/test/*.test.mjs
```
