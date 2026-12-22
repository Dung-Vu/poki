# Poki AGY Bridge

Lightweight zero-dependency OpenAI-compatible HTTP bridge (`Node.js 24+`) that runs the local Antigravity CLI (`agy`) on your Mac so Poki on iPhone can use Gemini / Antigravity models directly over Wi-Fi or Tailscale.

## Features

- `GET /health` — unauthenticated liveness check (`{ "ok": true, "service": "poki-agy-bridge" }`).
- `GET /v1/models` — discovers live models from `agy models` (5-minute cache).
- `POST /v1/responses` — returns `404` so Poki's `Automatic` probe falls back to `/v1/chat/completions`.
- `POST /v1/chat/completions` — supports non-streaming JSON and SSE streaming (`stream: true`), multimodal screenshots (`user` and `tool` turns), and OpenAI function calling (`tools[]` / `tool_choice`).

## How a request runs

The bridge keeps one `agy acp` process running and gives every request a new session on it, so a request pays neither the start-up of `agy` nor a file-reading round trip. Text streams to the client as the model writes it. The model ends its message with a `<tool_calls>` block to call tools; the bridge checks the block, asks once for a correction when it is malformed, and sends it on as OpenAI `tool_calls`.

That `agy` runs with its own config folder and an agent without tools, so it loads none of your MCP servers, hooks, or skills: text on the phone's screen cannot reach a tool on the Mac. Its folder, with the session history, is deleted when the process ends. The process is replaced after an hour, after the Mac slept, and after an error, which also picks up a switched account.

`AGY_BRIDGE_ENGINE=cli` starts `agy` for every request instead. It is several times slower and loads your own `agy` configuration, MCP servers included.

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

Open the printed `poki://agy-bridge?...` link on your iPhone (or scan it as a QR code) and tap **Allow** in Poki. Poki saves the Mac `.local` primary address, Tailscale/LAN backup addresses, Keychain bearer token, and selects `gemini-helium-medium` as your active chat model automatically.

You can also add it manually in Poki under **Settings › Models › Add Provider › Custom Endpoint** (**API:** `Chat Completions`, **Address:** `http://<mac>.local:8792/v1` or `http://<tailscale-ip>:8792/v1`, **Key:** your `AGY_BRIDGE_TOKEN`).

## Environment Variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `AGY_BRIDGE_TOKEN` | *(required, ≥ 16 chars)* | Bearer token verified with `timingSafeEqual`. |
| `AGY_BRIDGE_HOST` | `127.0.0.1` | Bind address (`0.0.0.0` for LAN / Tailscale). |
| `AGY_BRIDGE_PORT` | `8792` | HTTP port. |
| `AGY_BIN` | `agy` | Path to the `agy` CLI binary. |
| `AGY_BRIDGE_ENGINE` | `acp` | `acp` (one running `agy`) or `cli` (a new `agy` per request). |
| `AGY_BRIDGE_CONCURRENCY` | `4` | Max requests that run at the same time. |
| `AGY_TIMEOUT_MS` | `120000` | Per-turn timeout in ms. |
| `AGY_EFFORT` | *(unset)* | `cli` engine only: `--effort` (`none`, `low`, `medium`, `high`, `xhigh`, `max`). With `acp`, pick the effort in the model ID. |
| `AGY_BRIDGE_KEEPALIVE_MS` | `10000` | How often a silent stream sends an SSE comment. |
| `AGY_BRIDGE_MAX_IMAGES` | `12` | Max base64 images accepted per request. |

## Tests

```sh
node --test bridge/agy/test/*.test.mjs
```
