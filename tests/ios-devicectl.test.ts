import { expect, test } from "bun:test";
import { parseDevices } from "../ios/devicectl";

const device = (identifier: string, name: string, platform: string, connection: Record<string, string>, extra: { model?: string; os?: string } = {}) => ({
  identifier,
  deviceProperties: { name, ...extra.os ? { osVersionNumber: extra.os } : {} },
  hardwareProperties: { platform, ...extra.model ? { marketingName: extra.model } : {} },
  connectionProperties: connection,
});

test("parseDevices keeps paired iPhones and iPads, connected first, and reads their state", () => {
  const json = JSON.stringify({
    info: { outcome: "success", jsonVersion: 3 },
    result: {
      devices: [
        device("A", "Away", "iOS", { pairingState: "paired", tunnelState: "unavailable" }, { model: "iPhone 15", os: "18.1" }),
        device("B", "Desk", "iOS", { pairingState: "paired", tunnelState: "connected", transportType: "wired" }, { model: "iPad Air", os: "26.0" }),
        // On USB before CoreDevice opened a tunnel to it.
        device("C", "Cable", "iOS", { pairingState: "paired", tunnelState: "disconnected", transportType: "wired" }),
        device("D", "New", "iOS", { pairingState: "unpaired" }),
        device("E", "Watch", "watchOS", { pairingState: "paired", tunnelState: "connected" }),
        { identifier: "F", hardwareProperties: { platform: "iOS" } },
      ],
    },
  });
  expect(parseDevices(json)).toEqual([
    { identifier: "C", name: "Cable", model: undefined, os: undefined, state: "connected" },
    { identifier: "B", name: "Desk", model: "iPad Air", os: "26.0", state: "connected" },
    { identifier: "A", name: "Away", model: "iPhone 15", os: "18.1", state: "disconnected" },
    { identifier: "D", name: "New", model: undefined, os: undefined, state: "unpaired" },
  ]);
});

test("parseDevices reads no devices from an empty or failed listing", () => {
  expect(parseDevices(JSON.stringify({ result: { devices: [] } }))).toEqual([]);
  expect(parseDevices(JSON.stringify({ info: { outcome: "failed" } }))).toEqual([]);
});
