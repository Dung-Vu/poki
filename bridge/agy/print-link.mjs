#!/usr/bin/env node
/**
 * Prints the one-tap `poki://agy-bridge?...` deep link for pairing Poki iOS with a local Mac AGY Bridge.
 * Reads token from AGY_BRIDGE_TOKEN or ~/.local/share/poki-agy-bridge/token (never printed unless requested).
 */
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir, hostname, networkInterfaces } from "node:os";
import { join } from "node:path";

function tryExec(bin, args) {
  try {
    return execFileSync(bin, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return "";
  }
}

function detectLocalHost() {
  const local = tryExec("scutil", ["--get", "LocalHostName"]);
  if (local) return `${local}.local`;
  const host = hostname();
  return host.endsWith(".local") ? host : `${host}.local`;
}

function detectLanIPv4() {
  for (const entries of Object.values(networkInterfaces())) {
    for (const info of entries ?? []) {
      if (info.family === "IPv4" && !info.internal && !info.address.startsWith("100.")) {
        return info.address;
      }
    }
  }
  return "";
}

function detectTailscaleIPv4() {
  for (const bin of ["tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]) {
    const out = tryExec(bin, ["ip", "-4"]);
    if (/^100\./.test(out)) return out.split(/\s+/)[0];
  }
  return "";
}

const tokenFile = process.env.AGY_BRIDGE_TOKEN_FILE || join(homedir(), ".local", "share", "poki-agy-bridge", "token");
const token = (process.env.AGY_BRIDGE_TOKEN || (existsSync(tokenFile) ? readFileSync(tokenFile, "utf8") : "")).trim();
if (token.length < 16) {
  console.error(`Missing AGY_BRIDGE_TOKEN (or readable ${tokenFile} with >= 16 chars).`);
  process.exit(1);
}

const port = Number(process.env.AGY_BRIDGE_PORT) || 8792;
const model = (process.env.AGY_BRIDGE_DEFAULT_MODEL || "gemini-4-hydrogen-low").trim();
const primary = process.env.AGY_BRIDGE_PRIMARY_URL || `http://${detectLocalHost()}:${port}/v1`;
const backups = [];
const tailscale = detectTailscaleIPv4();
const lan = detectLanIPv4();
if (tailscale) backups.push(`http://${tailscale}:${port}/v1`);
if (lan) backups.push(`http://${lan}:${port}/v1`);

const params = new URLSearchParams();
params.set("url", primary);
for (const b of backups) params.append("backup", b);
params.set("model", model);
params.set("token", token);

console.log(`poki://agy-bridge?${params.toString()}`);
