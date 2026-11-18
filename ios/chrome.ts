import { existsSync } from "node:fs";
import { mkdir, readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { run } from "../android/process";
import { defaultCache, type Rect, type Skin } from "../android/skin";
import { maskIn, typeProfile, typeResources } from "./simctl";

/**
 * Simulator device frames, drawn from the user's own Xcode: a device type's profile names its
 * DeviceKit chrome, whose slices the screen helper renders around the screen (`--chrome`).
 * Nothing of Apple's ships with Tern; renders are cached per chrome, screen size and scale.
 */

const CHROME_ROOT = "/Library/Developer/DeviceKit/Chrome";

/** Where a device type's chrome and screen come from. */
export type Chrome = {
  /** The chrome bundle's `Contents/Resources` directory. */
  resources: string;
  /** Its `chrome.json` identifier, as the device type names it. */
  identifier: string;
  /** The screen in pixels, and pixels per point. */
  width: number;
  height: number;
  scale: number;
  /** The device type's framebuffer mask, which shapes the screen cut out of the frame. */
  mask?: string;
};

/** Where to look: a device type's resources directory, and the directory of chrome bundles. */
export type ChromeRoots = { types: (typeIdentifier: string) => Promise<string | undefined>; chrome: string };

const defaultRoots: ChromeRoots = { types: typeResources, chrome: CHROME_ROOT };

/** The chrome and screen of device type `typeIdentifier`; undefined when either is missing. */
export async function chromeFor(typeIdentifier: string, roots: ChromeRoots = defaultRoots): Promise<Chrome | undefined> {
  try {
    const resources = await roots.types(typeIdentifier);
    if (!resources) return undefined;
    const profile = await typeProfile(resources);
    const identifier = profile.chromeIdentifier;
    const width = Number(profile.mainScreenWidth), height = Number(profile.mainScreenHeight), scale = Number(profile.mainScreenScale);
    if (typeof identifier !== "string" || !(width > 0 && height > 0 && scale > 0)) return undefined;
    for (const entry of await readdir(roots.chrome)) {
      if (!entry.endsWith(".devicechrome")) continue;
      const bundle = path.join(roots.chrome, entry, "Contents", "Resources");
      const json = await readFile(path.join(bundle, "chrome.json"), "utf8").then(text => JSON.parse(text) as { identifier?: string }).catch(() => undefined);
      if (json?.identifier === identifier) return { resources: bundle, identifier, width, height, scale, mask: maskIn(resources, profile) };
    }
    return undefined;
  } catch {
    return undefined;
  }
}

type Layout = { width: number; height: number; display: Rect };

function layoutOf(text: string): Layout | undefined {
  const parsed = JSON.parse(text) as Partial<Layout>;
  const { width, height, display } = parsed;
  const whole = (value: unknown) => Number.isInteger(value) && (value as number) >= 0;
  if (!whole(width) || !whole(height) || !display || ![display.x, display.y, display.width, display.height].every(whole)) return undefined;
  return { width: width!, height: height!, display };
}

/**
 * Device type `typeIdentifier`'s frame, rendered by the screen helper at `helper` on first use and
 * cached under `cache`; undefined when the type has no chrome or rendering fails.
 */
export async function chromeSkin(typeIdentifier: string, helper: string, cache = defaultCache(), roots: ChromeRoots = defaultRoots): Promise<Skin | undefined> {
  try {
    const chrome = await chromeFor(typeIdentifier, roots);
    if (!chrome) return undefined;
    const base = path.join(cache, "ios", `${chrome.identifier}-${chrome.width}x${chrome.height}@${chrome.scale}`);
    const art = `${base}.rgba`, json = `${base}.json`;
    if (!existsSync(art) || !existsSync(json)) {
      await mkdir(path.dirname(base), { recursive: true });
      const temporary = `${base}.${process.pid}.${Date.now()}.tmp`;
      try {
        const printed = await run(helper, [
          "--chrome", chrome.resources,
          "--screen-width", String(chrome.width), "--screen-height", String(chrome.height), "--scale", String(chrome.scale),
          ...chrome.mask ? ["--mask", chrome.mask] : [],
          "--out", `${temporary}.rgba`,
        ], { timeout: 60_000 });
        const line = printed.trim().split("\n").at(-1) ?? "";
        const layout = layoutOf(line);
        // A render whose art does not fill its layout is not kept, so it is tried again next time.
        if (!layout || (await stat(`${temporary}.rgba`)).size !== layout.width * layout.height * 4) return undefined;
        await writeFile(`${temporary}.json`, line);
        // The art goes in first: a reader takes the pair only once the layout exists.
        await rename(`${temporary}.rgba`, art);
        await rename(`${temporary}.json`, json);
      } finally {
        await rm(`${temporary}.rgba`, { force: true });
        await rm(`${temporary}.json`, { force: true });
      }
    }
    const layout = layoutOf(await readFile(json, "utf8"));
    const data = await readFile(art);
    if (!layout || data.length !== layout.width * layout.height * 4) return undefined;
    return { width: layout.width, height: layout.height, display: layout.display, art: data };
  } catch {
    return undefined;
  }
}
