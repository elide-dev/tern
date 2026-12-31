import { existsSync } from "node:fs";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { errorMessage, run } from "../android/process";

/** iOS simulators through `xcrun simctl`; nothing here starts Simulator.app or Device Hub. */

export type Simulator = {
  udid: string; name: string; state: string;
  runtime: string; runtimeIdentifier: string; type: string; typeIdentifier: string;
};
export type Runtime = { identifier: string; name: string; version: string; types: { identifier: string; name: string }[] };

type RawDevice = { udid: string; name: string; state: string; isAvailable?: boolean; deviceTypeIdentifier?: string };
type RawType = { identifier: string; name: string; productFamily?: string; bundlePath?: string };
type RawRuntime = { identifier: string; name: string; version: string; platform?: string; isAvailable?: boolean; supportedDeviceTypes?: RawType[] };
type ListJson = { devices?: Record<string, RawDevice[]>; runtimes?: RawRuntime[]; devicetypes?: RawType[] };

const IOS_RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-";
const NO_RUNTIME = "No iOS simulator runtime is installed. Install one with: xcodebuild -downloadPlatform iOS";
const HUB_STATE = "com.apple.coredevice.dtuhidd.active";

export class XcodeError extends Error {
  constructor(message: string, readonly code: "no-xcode" | "first-launch") {
    super(message);
  }
}

/** Fails with the command that fixes it when this Mac cannot run simulators. */
export async function preflight(): Promise<void> {
  if (process.platform !== "darwin") throw new XcodeError("iOS simulators require macOS with Xcode.", "no-xcode");
  try {
    await run("xcodebuild", ["-checkFirstLaunchStatus"], { timeout: 20_000 });
  } catch (error) {
    // Without Xcode, /usr/bin/xcodebuild is a shim that says it requires Xcode.
    const message = errorMessage(error);
    if (message.startsWith("Cannot run ") || /requires Xcode|active developer directory/.test(message)) {
      throw new XcodeError("Xcode is required for iOS simulators. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app", "no-xcode");
    }
    throw new XcodeError("Xcode's first launch is not complete. Run: sudo xcodebuild -runFirstLaunch", "first-launch");
  }
}

const lastSegment = (identifier: string) => identifier.slice(identifier.lastIndexOf(".") + 1);
/** "18.2" from a runtime's version, else from an identifier such as …SimRuntime.iOS-18-2. */
const versionOf = (identifier: string, runtime?: RawRuntime) => runtime?.version ?? identifier.slice(IOS_RUNTIME.length).replaceAll("-", ".");
/** Numeric comparison by dotted segment; a missing segment counts as 0. */
const compareVersions = (a: string, b: string) => {
  const left = a.split(".").map(Number), right = b.split(".").map(Number);
  for (let i = 0; i < Math.max(left.length, right.length); i++) {
    const delta = (left[i] || 0) - (right[i] || 0);
    if (delta) return delta;
  }
  return 0;
};

/** Available iOS simulators: booted first, then newest runtime, then name. */
export function parseList(json: string): Simulator[] {
  const list = JSON.parse(json) as ListJson;
  const runtimes = new Map((list.runtimes ?? []).map(runtime => [runtime.identifier, runtime]));
  const types = new Map((list.devicetypes ?? []).map(type => [type.identifier, type]));
  const simulators: (Simulator & { version: string })[] = [];
  for (const [identifier, devices] of Object.entries(list.devices ?? {})) {
    if (!identifier.startsWith(IOS_RUNTIME)) continue;
    const runtime = runtimes.get(identifier);
    for (const device of devices) {
      if (device.isAvailable !== true) continue;
      const typeIdentifier = device.deviceTypeIdentifier ?? "";
      simulators.push({
        udid: device.udid, name: device.name, state: device.state,
        runtime: runtime?.name ?? lastSegment(identifier), runtimeIdentifier: identifier,
        type: types.get(typeIdentifier)?.name ?? lastSegment(typeIdentifier), typeIdentifier,
        version: versionOf(identifier, runtime),
      });
    }
  }
  simulators.sort((a, b) => Number(b.state === "Booted") - Number(a.state === "Booted")
    || compareVersions(b.version, a.version) || a.name.localeCompare(b.name));
  return simulators.map(({ version: _, ...simulator }) => simulator);
}

/** Installed iOS runtimes and the iPhone and iPad types each supports. */
export function parseRuntimes(json: string): Runtime[] {
  const list = JSON.parse(json) as ListJson;
  return (list.runtimes ?? []).filter(runtime => runtime.isAvailable === true && runtime.platform === "iOS").map(runtime => ({
    identifier: runtime.identifier, name: runtime.name, version: runtime.version,
    types: (runtime.supportedDeviceTypes ?? []).filter(type => type.productFamily === "iPhone" || type.productFamily === "iPad")
      .map(type => ({ identifier: type.identifier, name: type.name })),
  }));
}

const simctl = (args: string[], options: { timeout: number; signal?: AbortSignal; input?: string }) => run("xcrun", ["simctl", ...args], options);
const listJson = () => simctl(["list", "--json", "devices", "runtimes", "devicetypes"], { timeout: 30_000 });

export async function list(): Promise<{ simulators: Simulator[]; warnings: string[] }> {
  const json = await listJson();
  return { simulators: parseList(json), warnings: parseRuntimes(json).length ? [] : [NO_RUNTIME] };
}

export async function runtimes(): Promise<Runtime[]> {
  return parseRuntimes(await listJson());
}

export async function find(udid: string): Promise<Simulator> {
  const simulator = (await list()).simulators.find(item => item.udid.toUpperCase() === udid.toUpperCase());
  if (!simulator) throw new Error(`No simulator ${udid}.`);
  return simulator;
}

/** Creates a simulator; returns its UDID. */
export async function create(name: string, type: string, runtime: string): Promise<string> {
  const json = await listJson();
  if (parseList(json).some(item => item.name === name && item.runtimeIdentifier === runtime)) {
    const label = parseRuntimes(json).find(item => item.identifier === runtime)?.name ?? runtime;
    throw new Error(`A simulator named ${name} already exists for ${label}.`);
  }
  return (await simctl(["create", name, type, runtime], { timeout: 60_000 })).trim();
}

/** Boots a simulator headless and waits until it has finished booting. */
export async function boot(udid: string, signal?: AbortSignal): Promise<void> {
  const { state } = await find(udid);
  if (state === "Booted") return;
  if (state !== "Booting") await simctl(["boot", udid], { timeout: 120_000, signal });
  await simctl(["bootstatus", udid, "-b"], { timeout: 300_000, signal });
}

export async function shutdown(udid: string): Promise<void> {
  await simctl(["shutdown", udid], { timeout: 60_000 });
}

export async function remove(udid: string): Promise<void> {
  const simulator = await find(udid);
  if (simulator.state !== "Shutdown") throw new Error(`Stop ${simulator.name} before deleting it.`);
  await simctl(["delete", udid], { timeout: 60_000 });
}

/** A device type's `Contents/Resources` directory, from the bundle `simctl list` names. */
export async function typeResources(typeIdentifier: string): Promise<string | undefined> {
  const list = JSON.parse(await listJson()) as ListJson;
  const bundle = list.devicetypes?.find(type => type.identifier === typeIdentifier)?.bundlePath;
  return bundle ? path.join(bundle, "Contents", "Resources") : undefined;
}

async function plist(file: string): Promise<Record<string, unknown>> {
  return JSON.parse(await run("plutil", ["-convert", "json", "-o", "-", file], { timeout: 10_000 }));
}

/** The `profile.plist` of a device type's resources directory, as JSON. */
export function typeProfile(resources: string): Promise<Record<string, unknown>> {
  return plist(path.join(resources, "profile.plist"));
}

/**
 * A device type's main screen, in pixels: from its profile, or from its `capabilities.plist`, where
 * Xcode 27.2 keeps it. Undefined when neither has it.
 */
export async function typeScreen(resources: string, profile: Record<string, unknown>): Promise<{ width: number; height: number; scale: number } | undefined> {
  const screen = (width: unknown, height: unknown, scale: unknown) => {
    const size = { width: Number(width), height: Number(height), scale: Number(scale) };
    return size.width > 0 && size.height > 0 && size.scale > 0 ? size : undefined;
  };
  const own = screen(profile.mainScreenWidth, profile.mainScreenHeight, profile.mainScreenScale);
  if (own) return own;
  const { capabilities } = await plist(path.join(resources, "capabilities.plist")) as { capabilities?: { ScreenDimensionsCapability?: Record<string, unknown> } };
  const main = capabilities?.ScreenDimensionsCapability;
  return main && screen(main["main-screen-width"], main["main-screen-height"], main["main-screen-scale"]);
}

/** The framebuffer mask (a PDF of the screen's shape) a device type's profile names, when it exists. */
export function maskIn(resources: string, profile: Record<string, unknown>): string | undefined {
  const name = profile.framebufferMask;
  if (typeof name !== "string" || !name) return undefined;
  const file = path.join(resources, name.endsWith(".pdf") ? name : `${name}.pdf`);
  return existsSync(file) ? file : undefined;
}

/** The device type's framebuffer mask (a PDF of the screen's shape), when Xcode ships one. */
export async function mask(typeIdentifier: string): Promise<string | undefined> {
  try {
    const resources = await typeResources(typeIdentifier);
    return resources ? maskIn(resources, await typeProfile(resources)) : undefined;
  } catch {
    return undefined;
  }
}

/** notifyutil -g prints "NAME VALUE"; Device Hub's guest daemon sets the value to 1. */
export function shadowedOutput(text: string): boolean {
  return / 1$/.test(text.trim());
}

/** Whether Xcode 27's Device Hub holds the simulator's input (its runtimes then drop the legacy input services). */
export async function shadowed(udid: string): Promise<boolean> {
  try {
    return shadowedOutput(await simctl(["spawn", udid, "notifyutil", "-g", HUB_STATE], { timeout: 5_000 }));
  } catch {
    return false;
  }
}

/** Takes input back from Device Hub: SpringBoard restarts and running apps end. */
export async function reclaim(udid: string): Promise<void> {
  await simctl(["spawn", udid, "notifyutil", "-s", HUB_STATE, "0"], { timeout: 10_000 });
  await simctl(["spawn", udid, "launchctl", "kickstart", "-k", "system/com.apple.backboardd"], { timeout: 30_000 });
  await delay(4000);
}

/** Puts text on the simulator's pasteboard. */
export async function pbcopy(udid: string, text: string): Promise<void> {
  await simctl(["pbcopy", udid], { timeout: 5_000, input: text });
}
