import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import path from "node:path";
import { parseList, parseRuntimes, shadowedOutput } from "../ios/simctl";

const IOS_18 = "com.apple.CoreSimulator.SimRuntime.iOS-18-2";
const IOS_26 = "com.apple.CoreSimulator.SimRuntime.iOS-26-0";
const WATCH = "com.apple.CoreSimulator.SimRuntime.watchOS-11-2";
const IPHONE = "com.apple.CoreSimulator.SimDeviceType.iPhone-16";
const IPAD = "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M2";
const WATCH_TYPE = "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-10-46mm";
const type = (identifier: string, name: string, productFamily: string) => ({ identifier, name, productFamily, bundlePath: `/Library/${name}.simdevicetype` });
const device = (udid: string, name: string, state: string, deviceTypeIdentifier: string, isAvailable = true) => ({ udid, name, state, isAvailable, deviceTypeIdentifier });

const FIXTURE = JSON.stringify({
  devicetypes: [type(IPHONE, "iPhone 16", "iPhone"), type(IPAD, "iPad Air 11-inch (M2)", "iPad"), type(WATCH_TYPE, "Apple Watch Series 10 (46mm)", "Apple Watch")],
  runtimes: [
    { identifier: IOS_18, name: "iOS 18.2", version: "18.2", platform: "iOS", isAvailable: true, supportedDeviceTypes: [type(IPHONE, "iPhone 16", "iPhone"), type(WATCH_TYPE, "Apple Watch Series 10 (46mm)", "Apple Watch")] },
    { identifier: IOS_26, name: "iOS 26.0", version: "26.0", platform: "iOS", isAvailable: true, supportedDeviceTypes: [type(IPHONE, "iPhone 16", "iPhone"), type(IPAD, "iPad Air 11-inch (M2)", "iPad")] },
    { identifier: WATCH, name: "watchOS 11.2", version: "11.2", platform: "watchOS", isAvailable: true, supportedDeviceTypes: [type(WATCH_TYPE, "Apple Watch Series 10 (46mm)", "Apple Watch")] },
  ],
  devices: {
    [IOS_18]: [
      device("11111111-1111-1111-1111-111111111111", "Alpha", "Shutdown", IPHONE),
      device("22222222-2222-2222-2222-222222222222", "Zulu", "Booted", IPHONE),
      device("33333333-3333-3333-3333-333333333333", "Broken", "Shutdown", IPHONE, false),
    ],
    [IOS_26]: [
      device("44444444-4444-4444-4444-444444444444", "Bravo", "Shutdown", IPAD),
      device("55555555-5555-5555-5555-555555555555", "Mike", "Booted", "com.apple.CoreSimulator.SimDeviceType.iPhone-Unknown"),
    ],
    [WATCH]: [device("66666666-6666-6666-6666-666666666666", "Watch", "Booted", WATCH_TYPE)],
  },
});

describe("parseList", () => {
  test("keeps available iOS simulators, booted first, newest runtime, then name", () => {
    const simulators = parseList(FIXTURE);
    expect(simulators.map(item => item.name)).toEqual(["Mike", "Zulu", "Bravo", "Alpha"]);
    expect(simulators[1]).toEqual({
      udid: "22222222-2222-2222-2222-222222222222", name: "Zulu", state: "Booted",
      runtime: "iOS 18.2", runtimeIdentifier: IOS_18, type: "iPhone 16", typeIdentifier: IPHONE,
    });
    // An unknown device type falls back to its identifier's last segment.
    expect(simulators[0]!.type).toBe("iPhone-Unknown");
  });

  test("names a runtime missing from the runtimes array by its identifier", () => {
    const list = JSON.parse(FIXTURE);
    list.runtimes = [];
    expect(parseList(JSON.stringify(list)).find(item => item.name === "Alpha")?.runtime).toBe("iOS-18-2");
  });
});

test("parseRuntimes keeps iOS runtimes and their iPhone and iPad types", () => {
  expect(parseRuntimes(FIXTURE)).toEqual([
    { identifier: IOS_18, name: "iOS 18.2", version: "18.2", types: [{ identifier: IPHONE, name: "iPhone 16" }] },
    { identifier: IOS_26, name: "iOS 26.0", version: "26.0", types: [{ identifier: IPHONE, name: "iPhone 16" }, { identifier: IPAD, name: "iPad Air 11-inch (M2)" }] },
  ]);
});

test("shadowedOutput reads Device Hub's notify state", () => {
  expect(shadowedOutput("com.apple.coredevice.dtuhidd.active 1\n")).toBe(true);
  expect(shadowedOutput("com.apple.coredevice.dtuhidd.active 0")).toBe(false);
  expect(shadowedOutput("")).toBe(false);
});

describe("argument validation", () => {
  const cli = (...args: string[]) => spawnSync(process.execPath, [path.join(import.meta.dir, "..", "ios", "main.ts"), ...args], { encoding: "utf8" });

  test("rejects a malformed UDID before touching Xcode", () => {
    const result = cli("stop", "--udid", "x", "--json");
    expect(result.status).toBe(1);
    expect(JSON.parse(result.stdout)).toEqual({ error: "Invalid simulator UDID x." });
  });

  test("delete requires --yes", () => {
    const result = cli("delete", "--udid", "11111111-1111-1111-1111-111111111111", "--json");
    expect(result.status).toBe(1);
    expect(JSON.parse(result.stdout).error).toBe("Deletion requires --yes. This permanently deletes the simulator and its data.");
  });
});
