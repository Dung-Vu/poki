/**
 * The Mac's home-network IPv4 address, or "" without one. Skips Tailscale (100.x) and the address a USB
 * cable gives itself (169.254.x), which is gone when the cable is; en0 (Wi-Fi on a MacBook) comes first.
 */
export function pickLanIPv4(interfaces) {
  const names = Object.keys(interfaces).sort((a, b) => Number(b === "en0") - Number(a === "en0"));
  for (const name of names) {
    for (const info of interfaces[name] ?? []) {
      if (info.family === "IPv4" && !info.internal && !/^(100|169\.254)\./.test(info.address)) return info.address;
    }
  }
  return "";
}
