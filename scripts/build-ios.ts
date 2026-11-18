import { copyFile, mkdir, readdir, rename } from "node:fs/promises";
import path from "node:path";

const root = path.resolve(import.meta.dir, "..");
const dist = path.join(root, "dist");
await mkdir(dist, { recursive: true });
const temporary = path.join(dist, ".elide-tern-ios.new");
const result = await Bun.build({
  entrypoints: [path.join(root, "ios/main.ts")],
  target: "bun",
  compile: { outfile: temporary, autoloadDotenv: false, autoloadBunfig: false },
  minify: true,
});
if (!result.success) {
  for (const message of result.logs) console.error(message);
  process.exitCode = 1;
} else {
  await rename(temporary, path.join(dist, "elide-tern-ios"));
  console.log("Built dist/elide-tern-ios");
}

// The SimulatorKit screen helper: Swift, compiled directly without a package manifest.
const screen = path.join(root, "ios", "screen");
const sources = (await readdir(screen)).filter(name => name.endsWith(".swift")).sort().map(name => path.join(screen, name));
const screenTemporary = path.join(dist, ".elide-tern-ios-screen.new");
const swiftc = Bun.spawnSync(["xcrun", "swiftc", "-O", "-swift-version", "5", "-target", "arm64-apple-macos14.0", ...sources, "-o", screenTemporary], { stdio: ["ignore", "inherit", "inherit"] });
if (swiftc.exitCode !== 0) {
  console.error("swiftc failed to build the iOS screen helper.");
  process.exitCode = 1;
} else {
  await rename(screenTemporary, path.join(dist, "elide-tern-ios-screen"));
  await copyFile(path.join(screen, "LICENSE"), path.join(dist, "elide-tern-ios-screen.LICENSE"));
  console.log("Built dist/elide-tern-ios-screen");
}
