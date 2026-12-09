import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, readdir, readFile, rename, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";
import index from "./frames.json";
import { parseLayout } from "./layout";

/**
 * Device frames: the emulator's skin art (an SDK `skins/` directory, else AOSP's device art,
 * downloaded from android.googlesource.com) drawn around the screen, or a generic frame of the
 * screen's shape when no art exists.
 * Every image here is straight-alpha RGBA unless named otherwise.
 */

/** Quarter turns counterclockwise: at 1 the device's natural top edge is at the left. */
export type Rotation = 0 | 1 | 2 | 3;
export type Size = { width: number; height: number };
export type Rect = Size & { x: number; y: number };
/** A display's camera cutout: closed outlines (x, y pairs) in a natural-orientation display of this size. */
export type Cutout = Size & { contours: number[][] };
/** What a display reports of its own shape. */
export type Shape = { cornerRadius?: number; cutout?: Cutout };
/** What a device knows about itself; width/height are the display's natural (rotation 0) size in pixels. */
export type Model = Size & Shape & { avd?: string; device?: string; model?: string; skins: string[] };
/**
 * A frame in natural orientation; without `art` it is drawn procedurally, `cutout` included.
 * `measured` is the shape its mask leaves visible; absent without a mask.
 */
export type Skin = Size & { display: Rect; cornerRadius?: number; cutout?: Cutout; measured?: Shape; art?: Buffer };

/** One posture of a frame: its directory under the index's source, display size and files by SHA-256. */
export type FrameVariant = { path: string; display: Size; files: Record<string, string> };
/** AOSP's device art at one commit (scripts/import-frames.ts writes android/frames.json). */
export type FrameIndex = {
  source: string;
  /** `id` is the emulator hardware profile; `devices` (codenames) and `models` are lowercase. */
  frames: { id: string; devices: string[]; models: string[]; variants: FrameVariant[] }[];
};

const BODY: readonly [number, number, number] = [18, 18, 20];
const RIM: readonly [number, number, number] = [84, 84, 90];

const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

/** RGBA pixels of an 8-bit, non-interlaced RGBA (colour type 6) or RGB (2) PNG. */
export function decodePng(bytes: Uint8Array): Size & { data: Buffer } {
  const png = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (png.length < 33 || !png.subarray(0, 8).equals(PNG_SIGNATURE)) throw new Error("Not a PNG image");
  let width = 0, height = 0, channels = 0;
  const idat: Buffer[] = [];
  for (let at = 8; at + 8 <= png.length;) {
    const length = png.readUInt32BE(at), type = png.toString("latin1", at + 4, at + 8), body = png.subarray(at + 8, at + 8 + length);
    if (type === "IHDR") {
      width = body.readUInt32BE(0);
      height = body.readUInt32BE(4);
      const depth = body[8], colour = body[9], interlace = body[12];
      if (depth !== 8 || (colour !== 6 && colour !== 2) || interlace !== 0) throw new Error("Unsupported PNG format");
      channels = colour === 6 ? 4 : 3;
    } else if (type === "IDAT") idat.push(body);
    else if (type === "IEND") break;
    at += 12 + length;
  }
  if (!width || !height || !channels || !idat.length) throw new Error("Incomplete PNG image");
  const raw = zlib.inflateSync(Buffer.concat(idat));
  const stride = width * channels;
  if (raw.length < (stride + 1) * height) throw new Error("Truncated PNG image");
  const rows = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)]!, from = y * (stride + 1) + 1, row = y * stride, above = row - stride;
    for (let i = 0; i < stride; i++) {
      const a = i >= channels ? rows[row + i - channels]! : 0, b = y ? rows[above + i]! : 0, c = y && i >= channels ? rows[above + i - channels]! : 0;
      let predicted: number;
      switch (filter) {
        case 0: predicted = 0; break;
        case 1: predicted = a; break;
        case 2: predicted = b; break;
        case 3: predicted = (a + b) >> 1; break;
        case 4: {
          const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
          predicted = pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
          break;
        }
        default: throw new Error("Invalid PNG filter");
      }
      rows[row + i] = (raw[from + i]! + predicted) & 0xff;
    }
  }
  if (channels === 4) return { width, height, data: rows };
  const data = Buffer.alloc(width * height * 4);
  for (let i = 0, o = 0; i < rows.length; i += 3, o += 4) {
    data[o] = rows[i]!; data[o + 1] = rows[i + 1]!; data[o + 2] = rows[i + 2]!; data[o + 3] = 255;
  }
  return { width, height, data };
}

/** WebP or PNG, through Bun's encoder to a PNG this module decodes. */
const decodeImage = async (bytes: Uint8Array) => decodePng(await new Bun.Image(bytes).png().bytes());

/** The frame's size and display rectangle turned `rotation` quarter turns counterclockwise. */
export function oriented(skin: Skin, rotation: Rotation): Size & { display: Rect } {
  const { width: W, height: H, display: { x, y, width, height } } = skin;
  switch (rotation) {
    case 0: return { width: W, height: H, display: { x, y, width, height } };
    case 1: return { width: H, height: W, display: { x: y, y: W - x - width, width: height, height: width } };
    case 2: return { width: W, height: H, display: { x: W - x - width, y: H - y - height, width, height } };
    case 3: return { width: H, height: W, display: { x: H - y - height, y: x, width: height, height: width } };
  }
}

/** Whether the skin's display has the shape of `size`, within 2 %. */
export function matches(skin: { display: Size }, size: Size): boolean {
  const wanted = size.width / size.height;
  return Math.abs(skin.display.width / skin.display.height - wanted) <= 0.02 * wanted;
}

/** A generic frame for a display of `size`: an even bezel, rounded corners and the display's cutout. */
export function stockSkin(size: Size, cornerRadius?: number, cutout?: Cutout): Skin {
  const { width, height } = size, short = Math.min(width, height);
  const bezel = Math.round(0.035 * short);
  const radius = cornerRadius ?? Math.round((Math.max(width, height) / short >= 1.5 ? 0.08 : 0.03) * short);
  return { width: width + 2 * bezel, height: height + 2 * bezel, display: { x: bezel, y: bezel, width, height }, cornerRadius: radius, ...cutout ? { cutout } : {} };
}

/** An SVG path as closed outlines of straight segments. */
function flattenPath(path: string): number[][] {
  const tokens = path.match(/[a-zA-Z]|-?(?:\d+\.?\d*|\.\d+)(?:e-?\d+)?/g) ?? [];
  const contours: number[][] = [];
  let current: number[] = [], at = 0, command = "", previous = "";
  let x = 0, y = 0, startX = 0, startY = 0, controlX = 0, controlY = 0;
  const number = () => {
    const value = Number(tokens[at++]);
    if (!Number.isFinite(value)) throw new Error("Unsupported cutout path");
    return value;
  };
  const line = (toX: number, toY: number) => { current.push(toX, toY); x = toX; y = toY; };
  /** Sixteen segments along `point` (t from 0 to 1), which ends the curve. */
  const curve = (point: (t: number) => [number, number]) => { for (let step = 1; step <= 16; step++) line(...point(step / 16)); };
  const bezier = (x1: number, y1: number, x2: number, y2: number, x3: number, y3: number) => {
    const x0 = x, y0 = y;
    curve(t => {
      const u = 1 - t, a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t;
      return [a * x0 + b * x1 + c * x2 + d * x3, a * y0 + b * y1 + c * y2 + d * y3];
    });
  };
  while (at < tokens.length) {
    if (/[a-zA-Z]/.test(tokens[at]!)) command = tokens[at++]!;
    else if (!command || command === "Z" || command === "z") throw new Error("Unsupported cutout path");
    const relative = command === command.toLowerCase(), baseX = relative ? x : 0, baseY = relative ? y : 0, kind = command.toUpperCase();
    switch (kind) {
      case "M":
        if (current.length) contours.push(current);
        x = startX = baseX + number(); y = startY = baseY + number();
        current = [x, y];
        command = relative ? "l" : "L";
        break;
      case "L": line(baseX + number(), baseY + number()); break;
      case "H": line(baseX + number(), y); break;
      case "V": line(x, baseY + number()); break;
      case "Z": x = startX; y = startY; break;
      case "C": case "S": {
        // S continues the curve before it: its first control point mirrors that one's second.
        const smooth = kind === "S", mirrored = previous === "C" || previous === "S";
        const x1 = smooth ? (mirrored ? 2 * x - controlX : x) : baseX + number(), y1 = smooth ? (mirrored ? 2 * y - controlY : y) : baseY + number();
        const x2 = baseX + number(), y2 = baseY + number(), x3 = baseX + number(), y3 = baseY + number();
        bezier(x1, y1, x2, y2, x3, y3);
        controlX = x2; controlY = y2;
        break;
      }
      case "Q": case "T": {
        const smooth = kind === "T", mirrored = previous === "Q" || previous === "T";
        const qx = smooth ? (mirrored ? 2 * x - controlX : x) : baseX + number(), qy = smooth ? (mirrored ? 2 * y - controlY : y) : baseY + number();
        const x3 = baseX + number(), y3 = baseY + number();
        bezier(x + 2 / 3 * (qx - x), y + 2 / 3 * (qy - y), x3 + 2 / 3 * (qx - x3), y3 + 2 / 3 * (qy - y3), x3, y3);
        controlX = qx; controlY = qy;
        break;
      }
      case "A": {
        let rx = Math.abs(number()), ry = Math.abs(number());
        const turn = number() * Math.PI / 180, large = number() !== 0, sweep = number() !== 0, x0 = x, y0 = y, x1 = baseX + number(), y1 = baseY + number();
        if (!rx || !ry) { line(x1, y1); break; }
        // Endpoint to centre form (SVG implementation notes, F.6.5).
        const cos = Math.cos(turn), sin = Math.sin(turn), dx = (x0 - x1) / 2, dy = (y0 - y1) / 2;
        const px = cos * dx + sin * dy, py = cos * dy - sin * dx;
        const stretch = Math.sqrt(px * px / (rx * rx) + py * py / (ry * ry));
        if (stretch > 1) { rx *= stretch; ry *= stretch; }
        const span = rx * rx * py * py + ry * ry * px * px;
        const factor = (large === sweep ? -1 : 1) * Math.sqrt(Math.max(0, (rx * rx * ry * ry - span) / span));
        const cxp = factor * rx * py / ry, cyp = -factor * ry * px / rx;
        const cx = cos * cxp - sin * cyp + (x0 + x1) / 2, cy = sin * cxp + cos * cyp + (y0 + y1) / 2;
        const from = Math.atan2((py - cyp) / ry, (px - cxp) / rx);
        let delta = Math.atan2((-py - cyp) / ry, (-px - cxp) / rx) - from;
        if (sweep && delta < 0) delta += 2 * Math.PI;
        if (!sweep && delta > 0) delta -= 2 * Math.PI;
        curve(t => {
          const angle = from + delta * t, ex = rx * Math.cos(angle), ey = ry * Math.sin(angle);
          return [cx + cos * ex - sin * ey, cy + sin * ex + cos * ey];
        });
        break;
      }
      default: throw new Error("Unsupported cutout path");
    }
    previous = kind;
  }
  if (current.length) contours.push(current);
  return contours.filter(contour => contour.length >= 6);
}

/**
 * The cutout a display reports in `dumpsys display` (its `CutoutPathParserInfo{…}`), or undefined
 * without one. The specification is Android's: an SVG path for the top edge, measured from the
 * top centre unless `@left` or `@right` says otherwise, in pixels unless `@dp`, then optionally
 * one for the bottom edge after `@bottom`. Cutouts in the long edges (`@center_vertical`) are
 * not drawn.
 */
export function parseCutout(text: string): Cutout | undefined {
  const spec = /cutoutSpec=\{([^}]*)\}/.exec(text)?.[1]?.trim();
  const width = Number(/physicalDisplayWidth=(\d+)/.exec(text)?.[1]), height = Number(/physicalDisplayHeight=(\d+)/.exec(text)?.[1]);
  if (!spec || !width || !height) return undefined;
  const scale = /@dp\b/.test(spec) ? Number(/density=\{([\d.]+)\}/.exec(text)?.[1]) || 1 : 1;
  const originX = /@left\b/.test(spec) ? 0 : /@right\b/.test(spec) ? width : width / 2;
  const [top = "", bottom = ""] = spec.split("@center_vertical")[0]!.split("@bottom");
  try {
    const contours = [top, bottom].flatMap((path, index) => flattenPath(path.replaceAll(/@\w+/g, " "))
      .map(contour => contour.map((value, at) => value * scale + (at % 2 ? index * height : originX))));
    return contours.length ? { width, height, contours } : undefined;
  } catch {
    return undefined;
  }
}

/** The screen shape a skin's display mask leaves visible: its corner radius and camera blobs (each contour is a blob's bounding rectangle). */
export function measureMask(mask: Size & { data: Buffer }): Shape {
  const { width: W, height: H, data } = mask, short = Math.min(W, H), limit = Math.floor(short / 4);
  const solid = (x: number, y: number) => data[(y * W + x) * 4 + 3]! >= 128;
  // Each corner's art crosses the diagonal as one solid run; a quarter circle of radius r ends it 0.2929 r in.
  let edge = 0;
  const seeds: number[] = [];
  for (let corner = 0; corner < 4; corner++) {
    const right = corner & 1, bottom = corner & 2;
    for (let i = 0, seed = -1; i <= limit; i++) {
      const x = right ? W - 1 - i : i, y = bottom ? H - 1 - i : i;
      if (solid(x, y)) {
        if (seed < 0) seed = y * W + x;
      } else if (seed >= 0) {
        edge = Math.max(edge, i);
        if (!bottom) seeds.push(seed);
        break;
      }
    }
  }
  const cornerRadius = Math.round(edge / 0.2929);
  // Camera blobs: solid islands near the top edge that are neither corner art nor joined to a side.
  const band = Math.min(H, Math.round(0.1 * H)), least = 0.01 * W;
  const seen = new Uint8Array(W * band), stack = new Int32Array(W * band);
  const contours: number[][] = [];
  let size = 0;
  const visit = (at: number) => {
    if (seen[at] || data[at * 4 + 3]! < 128) return;
    seen[at] = 1;
    stack[size++] = at;
  };
  for (let start = 0; start < W * band; start++) {
    visit(start);
    if (!size) continue;
    let left = W, top = band, right = -1, bottom = -1, joined = false;
    while (size) {
      const at = stack[--size]!, x = at % W, y = (at - x) / W;
      left = Math.min(left, x); right = Math.max(right, x); top = Math.min(top, y); bottom = Math.max(bottom, y);
      if (x === 0 || x === W - 1 || seeds.includes(at)) joined = true;
      if (x > 0) visit(at - 1);
      if (x < W - 1) visit(at + 1);
      if (y > 0) visit(at - W);
      if (y < band - 1) visit(at + W);
    }
    if (joined || right + 1 - left < least || bottom + 1 - top < least) continue;
    contours.push([left, top, right + 1, top, right + 1, bottom + 1, left, bottom + 1]);
  }
  return { ...cornerRadius >= 0.02 * short ? { cornerRadius } : {}, ...contours.length ? { cutout: { width: W, height: H, contours } } : {} };
}

/**
 * Android cutout specifications (`config_mainBuiltInDisplayCutout`, `…RectApproximation`) for a
 * measured cutout: an ellipse inscribed in each blob's rectangle, and one rectangle from the top
 * edge down over all of them.
 */
export function cutoutSpec(cutout: Cutout): { path: string; rect: string } {
  const n = (value: number) => Number(value.toFixed(2));
  let L = Infinity, R = -Infinity, B = -Infinity;
  const ellipses = cutout.contours.map(contour => {
    let l = Infinity, t = Infinity, r = -Infinity, b = -Infinity;
    for (let at = 0; at < contour.length; at += 2) {
      l = Math.min(l, contour[at]!); r = Math.max(r, contour[at]!); t = Math.min(t, contour[at + 1]!); b = Math.max(b, contour[at + 1]!);
    }
    L = Math.min(L, l); R = Math.max(R, r); B = Math.max(B, b);
    const rx = n((r - l) / 2), ry = n((b - t) / 2);
    return `M ${n(l)},${n((t + b) / 2)} a ${rx},${ry} 0 1 0 ${n(r - l)},0 a ${rx},${ry} 0 1 0 ${n(l - r)},0 Z`;
  });
  return { path: `${ellipses.join(" ")} @left`, rect: `M ${n(L)},0 h ${n(R - L)} v ${n(B)} h ${n(L - R)} Z @left` };
}

/** Whether (x, y) is inside the outlines, by the even-odd rule. */
function inside(contours: number[][], x: number, y: number): boolean {
  let hit = false;
  for (const contour of contours) {
    for (let at = 0, before = contour.length - 2; at < contour.length; before = at, at += 2) {
      const ax = contour[at]!, ay = contour[at + 1]!, bx = contour[before]!, by = contour[before + 1]!;
      if ((ay > y) !== (by > y) && x < ax + (y - ay) * (bx - ax) / (by - ay)) hit = !hit;
    }
  }
  return hit;
}

/** Which parts of the frame's shape the device does not lay out around. Radii are compared by presence only: Google's own matching pairs differ by up to 40 %. */
export function shapeMismatch(frame: Shape, device: Shape): { corners: boolean; cutout: boolean } {
  const corners = !!frame.cornerRadius && !device.cornerRadius;
  const ours = frame.cutout, theirs = device.cutout;
  if (!ours) return { corners, cutout: false };
  if (!theirs) return { corners, cutout: true };
  const sx = theirs.width / ours.width, sy = theirs.height / ours.height;
  // A device cutout that does not cover a blob's centre sits somewhere else.
  const cutout = ours.contours.some(contour => {
    let x = 0, y = 0;
    for (let at = 0; at < contour.length; at += 2) { x += contour[at]!; y += contour[at + 1]!; }
    return !inside(theirs.contours, x / (contour.length / 2) * sx, y / (contour.length / 2) * sy);
  });
  return { corners, cutout };
}

/** Paints the skin's cutout, black, into `out` (RGBA, `size`), where the turned display fills `hole`. */
function drawCutout(out: Buffer, size: Size, skin: Skin, rotation: Rotation, hole: Rect): void {
  const cutout = skin.cutout!, W = cutout.width, H = cutout.height;
  const sx = hole.width / (rotation % 2 ? H : W), sy = hole.height / (rotation % 2 ? W : H);
  let left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
  const contours = cutout.contours.map(contour => {
    const placed = new Array<number>(contour.length);
    for (let at = 0; at < contour.length; at += 2) {
      const x = contour[at]!, y = contour[at + 1]!;
      const [tx, ty] = rotation === 1 ? [y, W - x] : rotation === 2 ? [W - x, H - y] : rotation === 3 ? [H - y, x] : [x, y];
      const px = placed[at] = hole.x + tx * sx, py = placed[at + 1] = hole.y + ty * sy;
      left = Math.min(left, px); right = Math.max(right, px); top = Math.min(top, py); bottom = Math.max(bottom, py);
    }
    return placed;
  });
  for (let py = Math.max(0, Math.floor(top)); py < Math.min(size.height, Math.ceil(bottom)); py++) {
    for (let px = Math.max(0, Math.floor(left)); px < Math.min(size.width, Math.ceil(right)); px++) {
      let samples = 0;
      for (let sample = 0; sample < 16; sample++) if (inside(contours, px + (sample % 4 + 0.5) / 4, py + ((sample >> 2) + 0.5) / 4)) samples++;
      if (!samples) continue;
      const at = (py * size.width + px) * 4, coverage = samples / 16, under = out[at + 3]! / 255 * (1 - coverage), alpha = coverage + under;
      for (let channel = 0; channel < 3; channel++) out[at + channel] = Math.round(out[at + channel]! * under / alpha);
      out[at + 3] = Math.round(alpha * 255);
    }
  }
}

/** Draws `top` over `bottom` (both RGBA) at (x, y) of `bottom`. */
function composite(bottom: Size & { data: Buffer }, top: Size & { data: Buffer }, x: number, y: number): void {
  for (let row = 0; row < top.height; row++) {
    for (let column = 0; column < top.width; column++) {
      const from = (row * top.width + column) * 4, to = ((y + row) * bottom.width + x + column) * 4;
      const sa = top.data[from + 3]! / 255;
      if (!sa) continue;
      const da = bottom.data[to + 3]! / 255, oa = sa + da * (1 - sa);
      for (let channel = 0; channel < 3; channel++) {
        bottom.data[to + channel] = Math.round((top.data[from + channel]! * sa + bottom.data[to + channel]! * da * (1 - sa)) / oa);
      }
      bottom.data[to + 3] = Math.round(oa * 255);
    }
  }
}

/** A skin from its `layout` and the images it names, read through `read`. */
export async function loadSkin(read: (name: string) => Promise<Uint8Array>): Promise<Skin> {
  const layout = parseLayout(new TextDecoder().decode(await read("layout")));
  const art = await decodeImage(await read(layout.background));
  const display = { x: layout.x, y: layout.y, width: layout.display.width, height: layout.display.height };
  if (display.x < 0 || display.y < 0 || display.x + display.width > art.width || display.y + display.height > art.height) {
    throw new Error("The skin's display does not fit its image");
  }
  // Old skins draw an opaque panel where the screen goes: clear it so the screen shows through.
  const centre = ((display.y + (display.height >> 1)) * art.width + display.x + (display.width >> 1)) * 4;
  if (art.data[centre + 3]! >= 128) {
    for (let row = display.y; row < display.y + display.height; row++) {
      art.data.fill(0, (row * art.width + display.x) * 4, (row * art.width + display.x + display.width) * 4);
    }
  }
  let measured: Shape = {};
  if (layout.mask) {
    const mask = await decodeImage(await read(layout.mask));
    if (mask.width === display.width && mask.height === display.height) {
      composite(art, mask, display.x, display.y);
      measured = measureMask(mask);
    }
  }
  return {
    width: art.width, height: art.height, display,
    ...layout.display.cornerRadius ? { cornerRadius: layout.display.cornerRadius } : {},
    ...measured.cornerRadius || measured.cutout ? { measured } : {},
    art: art.data,
  };
}

const sha256 = (data: Uint8Array | string) => createHash("sha256").update(data).digest("hex");

/** Writes through a temporary name, so a reader never sees part of a file. */
async function writeAtomic(file: string, data: Uint8Array | string): Promise<void> {
  await mkdir(path.dirname(file), { recursive: true });
  const temporary = `${file}.${process.pid}.${Date.now()}.tmp`;
  await writeFile(temporary, data);
  await rename(temporary, file);
}

/** The per-user cache of device frames. */
export function defaultCache(): string {
  if (process.platform === "darwin") return path.join(os.homedir(), "Library/Caches/elide-tern/device-frames");
  return path.join(process.env.XDG_CACHE_HOME || path.join(os.homedir(), ".cache"), "elide-tern/device-frames");
}

/** Skin directories under `directory`: itself when it holds a layout, else its posture subdirectories. */
async function candidates(directory: string): Promise<string[]> {
  if (existsSync(path.join(directory, "layout"))) return [directory];
  const names = (await readdir(directory, { withFileTypes: true }))
    .filter(entry => entry.isDirectory() && existsSync(path.join(directory, entry.name, "layout")))
    .map(entry => entry.name)
    .sort((a, b) => a === "default" ? -1 : b === "default" ? 1 : a.localeCompare(b));
  return names.map(name => path.join(directory, name));
}

async function localSkin(model: Model): Promise<Skin | undefined> {
  for (const directory of model.skins) {
    for (const candidate of await candidates(directory).catch(() => [])) {
      try {
        const layout = parseLayout(await readFile(path.join(candidate, "layout"), "utf8"));
        if (matches(layout, model)) return await loadSkin(name => readFile(path.join(candidate, name)));
      } catch {}
    }
  }
  return undefined;
}

/** A blob by its SHA-256, from the cache or `url` (gitiles' base64 file text); bytes that do not match the hash are refused. */
async function blob(hash: string, url: string, cache: string, fetcher: typeof fetch): Promise<Uint8Array> {
  const file = path.join(cache, "blobs", hash);
  const stored = await readFile(file).catch(() => undefined);
  if (stored) return stored;
  const response = await fetcher(`${url}?format=TEXT`, { signal: AbortSignal.timeout(15_000) });
  if (!response.ok) throw new Error(`Frame download failed (${response.status})`);
  const bytes = Buffer.from(await response.text(), "base64");
  if (sha256(bytes) !== hash) throw new Error("A downloaded frame file is corrupt");
  await writeAtomic(file, bytes);
  return bytes;
}

/** The first variant of the model's frame whose display has the model's shape: by profile id, else codename, else model name. */
function indexed(model: Model, frames: FrameIndex["frames"]): FrameVariant | undefined {
  const avd = model.avd?.toLowerCase(), device = model.device?.toLowerCase(), name = model.model?.toLowerCase();
  const frame = (avd && frames.find(frame => frame.id.toLowerCase() === avd))
    || (device && frames.find(frame => frame.devices.includes(device)))
    || (name && frames.find(frame => frame.models.includes(name)));
  return frame ? frame.variants.find(variant => matches(variant, model)) : undefined;
}

async function indexedSkin(model: Model, frames: FrameIndex, cache: string, fetcher: typeof fetch): Promise<Skin | undefined> {
  const variant = indexed(model, frames.frames);
  if (!variant) return undefined;
  const files = new Map<string, Uint8Array>();
  for (const [name, hash] of Object.entries(variant.files)) {
    files.set(name, await blob(hash, `${frames.source}/${variant.path}/${encodeURIComponent(name)}`, cache, fetcher));
  }
  const skin = await loadSkin(async name => {
    const bytes = files.get(name);
    if (!bytes) throw new Error(`The frame has no ${name}`);
    return bytes;
  });
  return matches(skin, model) ? skin : undefined;
}

/** The model's frame art: a local skin directory first, then AOSP's art; undefined when neither has it. */
export async function resolveSkin(model: Model, options: { index?: FrameIndex; cache?: string; fetch?: typeof fetch } = {}): Promise<Skin | undefined> {
  const cache = options.cache ?? defaultCache(), fetcher = options.fetch ?? globalThis.fetch;
  const local = await localSkin(model).catch(() => undefined);
  if (local) return local;
  return indexedSkin(model, options.index ?? index, cache, fetcher).catch(() => undefined);
}

/** The art turned into `rotation`, kept for the skin's latest rotation. */
const rotations = new WeakMap<Skin, { rotation: Rotation; data: Buffer }>();

function rotatedArt(skin: Skin, rotation: Rotation): Buffer {
  const art = skin.art!;
  if (!rotation) return art;
  const kept = rotations.get(skin);
  if (kept?.rotation === rotation) return kept.data;
  const { width: W, height: H } = skin, turned = oriented(skin, rotation);
  const data = Buffer.alloc(art.length), source = new Uint32Array(art.buffer, art.byteOffset, art.length / 4);
  const target = new Uint32Array(data.buffer, data.byteOffset, data.length / 4);
  for (let Y = 0; Y < turned.height; Y++) {
    for (let X = 0; X < turned.width; X++) {
      const [x, y] = rotation === 1 ? [W - 1 - Y, X] : rotation === 2 ? [W - 1 - X, H - 1 - Y] : [Y, H - 1 - X];
      target[Y * turned.width + X] = source[y * W + x]!;
    }
  }
  rotations.set(skin, { rotation, data });
  return data;
}

/** Box-filter taps of one axis: for each output pixel, source pixels and their weights (summing to 1 inside the source). */
function taps(count: number, origin: number, scale: number, limit: number): { index: Int32Array; weight: Float32Array; start: Int32Array } {
  const index: number[] = [], weight: number[] = [], start = new Int32Array(count + 1);
  for (let out = 0; out < count; out++) {
    start[out] = index.length;
    const from = (out - origin) / scale, to = (out + 1 - origin) / scale, span = to - from;
    for (let source = Math.floor(from); source < to; source++) {
      const covered = Math.min(to, source + 1) - Math.max(from, source);
      if (covered <= 0 || source < 0 || source >= limit) continue;
      index.push(source);
      weight.push(covered / span);
    }
  }
  start[count] = index.length;
  return { index: Int32Array.from(index), weight: Float32Array.from(weight), start };
}

/** Coverage (0–1) at pixel centre (x, y) of a rounded rectangle, from its signed distance. */
function cover(x: number, y: number, rect: Rect, radius: number): number {
  const r = Math.max(0, Math.min(radius, rect.width / 2, rect.height / 2));
  const qx = Math.abs(x - rect.x - rect.width / 2) - (rect.width / 2 - r), qy = Math.abs(y - rect.y - rect.height / 2) - (rect.height / 2 - r);
  const distance = Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) + Math.min(Math.max(qx, qy), 0) - r;
  return Math.max(0, Math.min(1, 0.5 - distance));
}

/**
 * The frame turned `rotation` and scaled into a `size` image whose transparent `hole` is where the
 * screen goes: the oriented display rectangle maps exactly onto `hole`.
 */
export function renderSkin(skin: Skin, rotation: Rotation, size: Size, hole: Rect): Buffer {
  const turned = oriented(skin, rotation);
  const sx = hole.width / turned.display.width, sy = hole.height / turned.display.height;
  const ox = hole.x - turned.display.x * sx, oy = hole.y - turned.display.y * sy;
  const out = Buffer.alloc(size.width * size.height * 4);
  if (!skin.art) {
    const scale = (sx + sy) / 2, radius = skin.cornerRadius ?? 0, bezel = Math.min(skin.display.x, skin.display.y);
    const body = { x: 0, y: 0, ...size }, rim = Math.max(1, Math.round(Math.min(size.width, size.height) / 300));
    const inner = { x: rim, y: rim, width: size.width - 2 * rim, height: size.height - 2 * rim };
    const bodyRadius = (radius + bezel) * scale, holeRadius = radius * scale;
    for (let py = 0; py < size.height; py++) {
      for (let px = 0; px < size.width; px++) {
        const x = px + 0.5, y = py + 0.5;
        const outer = cover(x, y, body, bodyRadius);
        if (!outer) continue;
        const face = cover(x, y, inner, bodyRadius - rim), alpha = outer * (1 - cover(x, y, hole, holeRadius));
        const at = (py * size.width + px) * 4;
        for (let channel = 0; channel < 3; channel++) out[at + channel] = Math.round(RIM[channel]! + (BODY[channel]! - RIM[channel]!) * face);
        out[at + 3] = Math.round(alpha * 255);
      }
    }
    if (skin.cutout) drawCutout(out, size, skin, rotation, hole);
    return out;
  }
  const art = rotatedArt(skin, rotation);
  const columns = taps(size.width, ox, sx, turned.width), rows = taps(size.height, oy, sy, turned.height);
  // Source rows any output row reads; the horizontal pass covers only those.
  const first = rows.index[0] ?? 0, last = rows.index.length ? rows.index[rows.index.length - 1]! : -1;
  const band = Math.max(0, last - first + 1), horizontal = new Float32Array(band * size.width * 4);
  for (let row = 0; row < band; row++) {
    const source = (first + row) * turned.width * 4, target = row * size.width * 4;
    for (let x = 0; x < size.width; x++) {
      let r = 0, g = 0, b = 0, a = 0;
      for (let tap = columns.start[x]!; tap < columns.start[x + 1]!; tap++) {
        const at = source + columns.index[tap]! * 4, alpha = art[at + 3]! * columns.weight[tap]!;
        r += art[at]! * alpha; g += art[at + 1]! * alpha; b += art[at + 2]! * alpha; a += alpha;
      }
      const at = target + x * 4;
      horizontal[at] = r; horizontal[at + 1] = g; horizontal[at + 2] = b; horizontal[at + 3] = a;
    }
  }
  for (let y = 0; y < size.height; y++) {
    for (let x = 0; x < size.width; x++) {
      let r = 0, g = 0, b = 0, a = 0;
      for (let tap = rows.start[y]!; tap < rows.start[y + 1]!; tap++) {
        const at = ((rows.index[tap]! - first) * size.width + x) * 4, weight = rows.weight[tap]!;
        r += horizontal[at]! * weight; g += horizontal[at + 1]! * weight; b += horizontal[at + 2]! * weight; a += horizontal[at + 3]! * weight;
      }
      if (a < 0.5) continue;
      const at = (y * size.width + x) * 4;
      out[at] = Math.round(r / a); out[at + 1] = Math.round(g / a); out[at + 2] = Math.round(b / a); out[at + 3] = Math.round(a);
    }
  }
  return out;
}

/** RGB to RGBA with the four corners cut round, antialiased. */
export function roundCorners(frame: Size & { data: Buffer }, radius: number): Buffer {
  const { width, height, data } = frame;
  const out = Buffer.alloc(width * height * 4);
  for (let i = 0, o = 0; i < width * height * 3; i += 3, o += 4) {
    out[o] = data[i]!; out[o + 1] = data[i + 1]!; out[o + 2] = data[i + 2]!; out[o + 3] = 255;
  }
  const r = Math.min(radius, Math.floor(width / 2), Math.floor(height / 2));
  for (let y = 0; y < r; y++) {
    for (let x = 0; x < r; x++) {
      const alpha = Math.round(Math.max(0, Math.min(1, r + 0.5 - Math.hypot(r - x - 0.5, r - y - 0.5))) * 255);
      if (alpha === 255) continue;
      for (const [cx, cy] of [[x, y], [width - 1 - x, y], [x, height - 1 - y], [width - 1 - x, height - 1 - y]] as const) out[(cy * width + cx) * 4 + 3] = alpha;
    }
  }
  return out;
}
