import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromeFor, chromeSkin, type ChromeRoots } from "../ios/chrome";

const roots: string[] = [];
afterAll(() => { for (const root of roots) rmSync(root, { recursive: true, force: true }); });

function temporary(): string {
  const root = mkdtempSync(path.join(os.tmpdir(), "tern-ios-chrome-"));
  roots.push(root);
  return root;
}

/** A device type naming chrome `identifier` and a mask, beside two chrome bundles, one of them that chrome. */
function fixture(identifier = "com.apple.dt.devicekit.chrome.phone11"): { roots: ChromeRoots; type: string; chrome: string } {
  const root = temporary();
  const type = path.join(root, "types", "iPhone.simdevicetype", "Contents", "Resources");
  mkdirSync(type, { recursive: true });
  writeFileSync(path.join(type, "profile.plist"), `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>chromeIdentifier</key><string>${identifier}</string>
  <key>framebufferMask</key><string>Mask</string>
  <key>mainScreenWidth</key><integer>1206</integer>
  <key>mainScreenHeight</key><integer>2622</integer>
  <key>mainScreenScale</key><real>3</real>
</dict></plist>
`);
  writeFileSync(path.join(type, "Mask.pdf"), "%PDF");
  const chromeRoot = path.join(root, "Chrome");
  for (const [name, id] of [["phone10", "com.apple.dt.devicekit.chrome.phone10"], ["phone11", "com.apple.dt.devicekit.chrome.phone11"]]) {
    const resources = path.join(chromeRoot, `${name}.devicechrome`, "Contents", "Resources");
    mkdirSync(resources, { recursive: true });
    writeFileSync(path.join(resources, "chrome.json"), JSON.stringify({ identifier: id, images: {} }));
  }
  return {
    roots: { types: async id => id === "iPhone" ? type : undefined, chrome: chromeRoot },
    type,
    chrome: path.join(chromeRoot, "phone11.devicechrome", "Contents", "Resources"),
  };
}

describe("chromeFor", () => {
  test("finds the chrome bundle the device type's profile names, with its screen and mask", async () => {
    const { roots, type, chrome } = fixture();
    expect(await chromeFor("iPhone", roots)).toEqual({
      resources: chrome, identifier: "com.apple.dt.devicekit.chrome.phone11",
      width: 1206, height: 2622, scale: 3, mask: path.join(type, "Mask.pdf"),
    });
  });

  test("is undefined for an unknown type or a chrome no bundle has", async () => {
    expect(await chromeFor("iPad", fixture().roots)).toBeUndefined();
    expect(await chromeFor("iPhone", fixture("com.apple.dt.devicekit.chrome.watch").roots)).toBeUndefined();
  });
});

describe("chromeSkin", () => {
  /** A helper that writes a 4×6 frame whose display is the middle 2×4, counting its runs. */
  function helper(root: string, layout = '{"width":4,"height":6,"display":{"x":1,"y":1,"width":2,"height":4}}'): { file: string; runs: string } {
    const file = path.join(root, "helper"), runs = path.join(root, "runs");
    writeFileSync(file, `#!/bin/sh
echo "$@" >> '${runs}'
while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
head -c 96 /dev/zero | LC_ALL=C tr '\\0' '\\377' > "$out"
echo '${layout}'
`);
    chmodSync(file, 0o755);
    return { file, runs };
  }

  test("renders once with the chrome's screen and mask, then serves the cache", async () => {
    const { roots, type, chrome } = fixture();
    const root = temporary(), cache = path.join(root, "cache");
    const { file, runs } = helper(root);
    const skin = await chromeSkin("iPhone", file, cache, roots);
    expect(skin).toEqual({ width: 4, height: 6, display: { x: 1, y: 1, width: 2, height: 4 }, art: Buffer.alloc(96, 255) });
    const args = readFileSync(runs, "utf8").trim().split(" ");
    expect(args.slice(0, 10)).toEqual([
      "--chrome", chrome, "--screen-width", "1206", "--screen-height", "2622", "--scale", "3", "--mask", path.join(type, "Mask.pdf"),
    ]);
    expect(existsSync(path.join(cache, "ios", "com.apple.dt.devicekit.chrome.phone11-1206x2622@3.rgba"))).toBe(true);
    expect(await chromeSkin("iPhone", file, cache, roots)).toEqual(skin);
    expect(readFileSync(runs, "utf8").trim().split("\n")).toHaveLength(1);
  });

  test("is undefined, caching nothing, when the helper's layout does not fit its art", async () => {
    const { roots } = fixture();
    const root = temporary(), cache = path.join(root, "cache");
    const { file, runs } = helper(root, '{"width":5,"height":6,"display":{"x":1,"y":1,"width":2,"height":4}}');
    expect(await chromeSkin("iPhone", file, cache, roots)).toBeUndefined();
    expect(await chromeSkin("iPhone", file, cache, roots)).toBeUndefined();
    // Tried again, not served a broken cache entry.
    expect(readFileSync(runs, "utf8").trim().split("\n")).toHaveLength(2);
  });
});
