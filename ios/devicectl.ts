import { mkdtemp, readFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { run } from "../android/process";

/**
 * iPhones and iPads paired with this Mac, through `xcrun devicectl` (Xcode 15 and later). They
 * are listed only: Elide runs iOS apps on simulators, and no public interface streams or drives a
 * device's screen.
 */
export type PhysicalDevice = {
  identifier: string; name: string; model?: string; os?: string;
  /** `connected`: reachable now (USB or network); `disconnected`: paired but not reachable; `unpaired`: not trusted yet. */
  state: "connected" | "disconnected" | "unpaired";
};

type Raw = Record<string, unknown>;
const record = (value: unknown): Raw => typeof value === "object" && value !== null && !Array.isArray(value) ? value as Raw : {};
const text = (value: unknown) => typeof value === "string" && value ? value : undefined;

/** The iOS and iPadOS devices in `devicectl list devices --json-output`, connected first, then by name. */
export function parseDevices(json: string): PhysicalDevice[] {
  const devices = record(record(JSON.parse(json)).result).devices;
  const found = (Array.isArray(devices) ? devices : []).flatMap((value): PhysicalDevice[] => {
    const device = record(value), hardware = record(device.hardwareProperties);
    const properties = record(device.deviceProperties), connection = record(device.connectionProperties);
    const identifier = text(device.identifier), name = text(properties.name);
    // devicectl also lists watches, TVs and Vision Pros; iPads report the iOS platform.
    if (!identifier || !name || hardware.platform !== "iOS") return [];
    // CoreDevice opens a device's tunnel on demand: a device on USB or the network has a transport
    // before it has a tunnel, and an unreachable one has its tunnel unavailable.
    const reachable = connection.tunnelState === "connected" || (text(connection.transportType) !== undefined && connection.tunnelState !== "unavailable");
    const state = connection.pairingState !== "paired" ? "unpaired" : reachable ? "connected" : "disconnected";
    return [{ identifier, name, model: text(hardware.marketingName), os: text(properties.osVersionNumber), state }];
  });
  return found.sort((a, b) => Number(b.state === "connected") - Number(a.state === "connected") || a.name.localeCompare(b.name));
}

/** Lists paired iPhones and iPads; devicectl writes its JSON to a file only. */
export async function devices(): Promise<PhysicalDevice[]> {
  const directory = await mkdtemp(path.join(os.tmpdir(), "elide-tern-devicectl-"));
  try {
    const output = path.join(directory, "devices.json");
    await run("xcrun", ["devicectl", "list", "devices", "--quiet", "--json-output", output], { timeout: 30_000 });
    return parseDevices(await readFile(output, "utf8"));
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}
