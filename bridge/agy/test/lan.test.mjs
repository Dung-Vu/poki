import assert from "node:assert/strict";
import test from "node:test";

import { pickLanIPv4 } from "../lib/lan.mjs";

const ip = (address, internal = false) => [{ family: "IPv4", address, internal }];

test("a plugged-in iPhone cable is never the Mac's address", () => {
  assert.equal(
    pickLanIPv4({ lo0: ip("127.0.0.1", true), en8: ip("169.254.29.36"), utun4: ip("100.64.0.2"), en0: ip("192.168.0.102") }),
    "192.168.0.102",
  );
  assert.equal(pickLanIPv4({ en8: ip("169.254.29.36") }), "");
});

test("Wi-Fi comes before other networks", () => {
  assert.equal(pickLanIPv4({ bridge100: ip("192.168.64.1"), en0: ip("192.168.0.102") }), "192.168.0.102");
});
