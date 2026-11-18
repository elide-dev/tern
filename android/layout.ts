/**
 * The emulator's skin `layout` format: `name {` opens a block, `}` closes it, `key value` sets a
 * value, blank and `#` lines are skipped. Imports nothing; scripts/import-frames.ts uses it too.
 */

export type Layout = { display: { width: number; height: number; cornerRadius?: number }; x: number; y: number; background: string; mask?: string };

type Block = { [key: string]: string | Block };

function parseBlocks(text: string): Block {
  const root: Block = {};
  const stack: Block[] = [root];
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const top = stack[stack.length - 1]!;
    if (line === "}") {
      if (stack.length === 1) throw new Error("Unsupported skin layout");
      stack.pop();
      continue;
    }
    const open = /^(\S+)\s*\{$/.exec(line);
    if (open) {
      const child: Block = {};
      top[open[1]!] = child;
      stack.push(child);
      continue;
    }
    const pair = /^(\S+)\s+(.*)$/.exec(line);
    if (pair) top[pair[1]!] = pair[2]!.trim();
  }
  return root;
}

const block = (value: string | Block | undefined) => typeof value === "object" ? value : undefined;
const text = (value: string | Block | undefined) => typeof value === "string" ? value : undefined;
const integer = (value: string | Block | undefined) => {
  const found = text(value);
  return found !== undefined && /^-?\d+$/.test(found) ? Number(found) : undefined;
};

export function parseLayout(source: string): Layout {
  const root = parseBlocks(source);
  const parts = block(root.parts), layouts = block(root.layouts);
  const display = block(block(block(parts?.device)?.display));
  const width = integer(display?.width), height = integer(display?.height), cornerRadius = integer(display?.corner_radius);
  if (!parts || !layouts || !width || !height) throw new Error("Unsupported skin layout");
  for (const entry of Object.values(layouts)) {
    const children = Object.values(block(entry) ?? {}).flatMap(value => block(value) ? [block(value)!] : []);
    const device = children.find(part => text(part.name) === "device" && (part.rotation === undefined || integer(part.rotation) === 0));
    if (!device) continue;
    const other = children.find(part => part !== device && text(part.name) !== undefined);
    const art = other && block(parts[text(other.name)!]);
    const background = text(block(art?.background)?.image);
    const x = integer(device.x), y = integer(device.y);
    if (!background || x === undefined || y === undefined) throw new Error("Unsupported skin layout");
    const mask = text(block(art?.foreground)?.mask);
    return { display: { width, height, ...cornerRadius ? { cornerRadius } : {} }, x, y, background, ...mask ? { mask } : {} };
  }
  throw new Error("Unsupported skin layout");
}
