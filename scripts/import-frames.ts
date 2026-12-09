/**
 * Writes android/frames.json, the index of AOSP's device art that android/skin.ts downloads frames
 * from, pinned to one commit of Android Studio's sources on android.googlesource.com.
 *
 *   bun scripts/import-frames.ts [--ref REF]
 *
 * REF (a branch, tag or commit) is resolved to its commit first, so the index never moves under
 * the hashes it records. Matching codenames and model names come from android/frame-devices.json.
 */
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { parseLayout } from "../android/layout";
import type { FrameIndex, FrameVariant } from "../android/skin";
import devices from "../android/frame-devices.json";

const REPOSITORY = "https://android.googlesource.com/platform/tools/adt/idea";
const ART = "artwork/resources/device-art-resources";
const output = path.join(import.meta.dir, "../android/frames.json");

let ref = "refs/heads/mirror-goog-studio-main";
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  if (argv[i] === "--ref" && argv[i + 1]) ref = argv[++i]!;
  else {
    console.error("usage: bun scripts/import-frames.ts [--ref REF]");
    process.exit(2);
  }
}

const sha256 = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");
const work = mkdtempSync(path.join(tmpdir(), "elide-tern-frames-"));

try {
  // Gitiles prefixes its JSON with `)]}'` against cross-site inclusion.
  const resolved = await fetch(`${REPOSITORY}/+/${ref}?format=JSON`);
  if (!resolved.ok) throw new Error(`Resolving ${ref} failed: HTTP ${resolved.status}`);
  const body: unknown = JSON.parse((await resolved.text()).replace(/^\)\]\}'\n/, ""));
  const commit = body && typeof body === "object" && "commit" in body ? body.commit : undefined;
  if (typeof commit !== "string" || !/^[0-9a-f]{40}$/.test(commit)) throw new Error(`${ref} did not resolve to a commit`);
  const url = `${REPOSITORY}/+archive/${commit}/${ART}.tar.gz`;
  console.error(`Downloading ${url}`);
  const response = await fetch(url);
  if (!response.ok) throw new Error(`Download failed: HTTP ${response.status}`);
  const archivePath = path.join(work, "art.tar.gz");
  writeFileSync(archivePath, new Uint8Array(await response.arrayBuffer()));
  const art = path.join(work, "art");
  mkdirSync(art);
  const tar = Bun.spawnSync(["tar", "-xzf", archivePath, "-C", art], { stderr: "inherit" });
  if (tar.exitCode !== 0) throw new Error("tar failed");

  const variants = new Map<string, FrameVariant[]>();
  const importVariant = (dir: string, id: string) => {
    const relative = path.relative(art, dir);
    try {
      const text = readFileSync(path.join(dir, "layout"));
      const layout = parseLayout(text.toString("utf8"));
      const files: Record<string, string> = { layout: sha256(text) };
      for (const file of [layout.background, layout.mask]) {
        if (file === undefined) continue;
        const full = path.join(dir, file);
        if (!existsSync(full)) {
          if (file === layout.background) throw new Error(`missing background ${file}`);
          console.error(`warning: ${relative}: missing mask ${file}, skipped`);
          continue;
        }
        files[file] = sha256(readFileSync(full));
      }
      const list = variants.get(id) ?? [];
      list.push({ path: relative, display: { width: layout.display.width, height: layout.display.height }, files });
      variants.set(id, list);
    } catch (error) {
      console.error(`warning: ${relative}: ${(error as Error).message}, skipped`);
    }
  };
  const subdirectories = (dir: string) =>
    readdirSync(dir)
      .filter(name => statSync(path.join(dir, name)).isDirectory())
      .sort((a, b) => Number(b === "default") - Number(a === "default") || a.localeCompare(b));
  for (const id of subdirectories(art)) {
    const dir = path.join(art, id);
    if (existsSync(path.join(dir, "layout"))) importVariant(dir, id);
    for (const name of subdirectories(dir)) {
      if (existsSync(path.join(dir, name, "layout"))) importVariant(path.join(dir, name), id);
    }
  }

  const known = devices as Record<string, { devices: string[]; models: string[] }>;
  for (const id of Object.keys(known)) {
    if (!variants.has(id)) console.error(`warning: frame-devices.json names ${id}, which the archive does not have`);
  }
  const index: FrameIndex = {
    source: `${REPOSITORY}/+/${commit}/${ART}`,
    frames: [...variants.keys()].sort().map(id => ({
      id,
      devices: (known[id]?.devices ?? []).map(value => value.toLowerCase()),
      models: (known[id]?.models ?? []).map(value => value.toLowerCase()),
      variants: variants.get(id)!,
    })),
  };
  writeFileSync(output, `${JSON.stringify(index, null, 1)}\n`);
  const variantCount = index.frames.reduce((total, frame) => total + frame.variants.length, 0);
  console.log(`Wrote ${path.relative(process.cwd(), output)}: ${index.frames.length} frames, ${variantCount} variants at ${commit}`);
} finally {
  rmSync(work, { recursive: true, force: true });
}
