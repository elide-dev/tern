import { chmod, copyFile, mkdir, rename } from "node:fs/promises";
import path from "node:path";

const root = path.resolve(import.meta.dir, "..");
const dist = path.join(root, "dist");
const platform = process.argv[2];
if (platform !== "android" && platform !== "ios") throw new Error("Expected android or ios");
await mkdir(dist, { recursive: true });
const name = `elide-tern-${platform}`;
const temporary = path.join(dist, `.${name}.new`);
// Tern passes its selected Elide explicitly. The shebang keeps direct terminal use working.
const result = await Bun.build({
  entrypoints: [path.join(root, platform, "main.ts")],
  target: "node",
  format: "esm",
  banner: "#!/usr/bin/env -S ELIDE_SURFACE=off ELIDE_TERN_SURFACE=off elide --ignore-version --no-env --no-properties",
  minify: true,
});
if (!result.success || result.outputs.length !== 1) throw new AggregateError(result.logs, `Cannot bundle ${name}`);
await Bun.write(temporary, result.outputs[0]!);
await chmod(temporary, 0o755);
await rename(temporary, path.join(dist, name));
if (platform === "android") await copyFile(path.join(root, "android/LICENSE"), path.join(dist, `${name}.LICENSE`));
console.log(`Built dist/${name}`);
