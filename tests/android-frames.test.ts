import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readdir, readFile, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";
import { frameArt, type Device } from "../android/display";
import { parseLayout } from "../android/layout";
import { cutoutSpec, loadSkin, measureMask, oriented, parseCutout, renderSkin, resolveSkin, roundCorners, shapeMismatch, stockSkin, type Cutout, type FrameIndex, type Skin } from "../android/skin";

type Rgba = readonly [number, number, number, number];

/** An 8-bit RGBA PNG, every row with filter 0. */
function encodePng(width: number, height: number, pixel: (x: number, y: number) => Rgba): Buffer {
  const raw = Buffer.alloc((width * 4 + 1) * height);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) raw.set(pixel(x, y), y * (width * 4 + 1) + 1 + x * 4);
  }
  const chunk = (type: string, body: Buffer) => {
    const length = Buffer.alloc(4), crc = Buffer.alloc(4), tagged = Buffer.concat([Buffer.from(type, "latin1"), body]);
    length.writeUInt32BE(body.length);
    crc.writeUInt32BE(zlib.crc32(tagged));
    return Buffer.concat([length, tagged, crc]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, 6, 0, 0, 0], 8);
  return Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk("IHDR", header), chunk("IDAT", zlib.deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

const layoutText = (display: { width: number; height: number }, x: number, y: number, mask?: string) => `
parts {
  device {
    display {
      width ${display.width}
      height ${display.height}
      x 0
      y 0
    }
  }
  portrait {
    background {
      image back.png
    }${mask ? `
    foreground {
      mask ${mask}
    }` : ""}
  }
}
layouts {
  portrait {
    width ${display.width + 2 * x}
    height ${display.height + 2 * y}
    part1 {
      name portrait
      x 0
      y 0
    }
    part2 {
      name device
      x ${x}
      y ${y}
    }
  }
}
`;

const RED: Rgba = [255, 0, 0, 255], GREY: Rgba = [40, 40, 40, 255], GREEN: Rgba = [0, 255, 0, 255], CLEAR: Rgba = [0, 0, 0, 0];

/** The fixture: a 20×30 opaque back with a red top bezel, display 10×20 at (5, 5), and a mask opaque only in its top-left pixel. */
const fixtureFiles = (): Map<string, Buffer> => new Map([
  ["layout", Buffer.from(layoutText({ width: 10, height: 20 }, 5, 5, "mask.png"))],
  ["back.png", encodePng(20, 30, (_x, y) => y < 5 ? RED : GREY)],
  ["mask.png", encodePng(10, 20, (x, y) => x === 0 && y === 0 ? GREEN : CLEAR)],
]);

async function writeSkin(directory: string, files: Map<string, Buffer>): Promise<string> {
  await mkdir(directory, { recursive: true });
  for (const [name, bytes] of files) await writeFile(path.join(directory, name), bytes);
  return directory;
}

const fromMap = (files: Map<string, Buffer>) => async (name: string) => {
  const bytes = files.get(name);
  if (!bytes) throw new Error(`missing ${name}`);
  return bytes;
};
const alpha = (image: Buffer, width: number, x: number, y: number) => image[(y * width + x) * 4 + 3]!;
const rgba = (image: Buffer, width: number, x: number, y: number) => [...image.subarray((y * width + x) * 4, (y * width + x) * 4 + 4)];
const temporary = () => mkdtemp(path.join(os.tmpdir(), "frames-"));
const sha256 = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");
const throwing: typeof fetch = Object.assign(async () => { throw new Error("no network"); }, { preconnect: () => {} });

describe("parseLayout", () => {
  test("reads a new-style skin with a mask and corner radius", () => {
    const pixel10 = `parts {
  device {
    display {
      width 1080
      height 2424
      x 0
      y 0
      corner_radius 87
    }
  }
  portrait {
    background {
      image back.webp
    }
    foreground {
      mask mask.webp
      cutout hole
    }
  }
}
layouts {
  portrait {
    width 1198
    height 2531
    event EV_SW:0:1
    part1 {
      name portrait
      x 0
      y 0
    }
    part2 {
      name device
      x 59
      y 55
    }
  }
}
`;
    expect(parseLayout(pixel10)).toEqual({ display: { width: 1080, height: 2424, cornerRadius: 87 }, x: 59, y: 55, background: "back.webp", mask: "mask.webp" });
  });

  test("takes the unrotated entry of an old-style skin", () => {
    const old = `# an old skin
parts {
  device {
    display {
      width 1080
      height 1920
    }
  }
  landscape {
    background {
      image land_back.webp
    }
    onion {
      image land_fore.webp
    }
  }
  portrait {
    background {
      image port_back.webp
    }
  }
}
layouts {
  landscape {
    part1 {
      name landscape
    }
    part2 {
      name device
      x 261
      y 1145
      rotation 3
    }
  }
  portrait {
    part1 {
      name portrait
    }
    part2 {
      name device
      x 144
      y 195
    }
  }
}
`;
    expect(parseLayout(old)).toEqual({ display: { width: 1080, height: 1920 }, x: 144, y: 195, background: "port_back.webp" });
  });
});

describe("oriented", () => {
  const skin: Skin = { width: 1209, height: 2553, display: { x: 60, y: 69, width: 1080, height: 2400 } };
  test("turns the frame and its display a quarter turn at a time", () => {
    expect(oriented(skin, 1)).toEqual({ width: 2553, height: 1209, display: { x: 69, y: 69, width: 2400, height: 1080 } });
    expect(oriented(skin, 2)).toEqual({ width: 1209, height: 2553, display: { x: 69, y: 84, width: 1080, height: 2400 } });
    expect(oriented(skin, 3)).toEqual({ width: 2553, height: 1209, display: { x: 84, y: 60, width: 2400, height: 1080 } });
  });
});

describe("loadSkin and renderSkin", () => {
  /** Three mask pixels over the cleared screen, read from a slice of a larger buffer. */
  const masked = async (base64: string) => {
    const mask = Buffer.concat([Buffer.from([0]), Buffer.from(base64, "base64")]).subarray(1);
    const skin = await loadSkin(fromMap(new Map([
      ["layout", Buffer.from(layoutText({ width: 3, height: 1 }, 0, 0, "mask"))],
      ["back.png", encodePng(3, 1, () => GREY)],
      ["mask", mask],
    ])));
    return skin.art!;
  };

  // Each encodes half-transparent red, opaque green and transparent blue.
  test.each([
    ["lossless WebP", "UklGRigAAABXRUJQVlA4TBsAAAAvAgAAEBcgEEjaH3qN+Q8BQdF1ywV2Qw0i+h8A"],
    ["indexed PNG with tRNS", "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABAgMAAABmjvwnAAAACVBMVEX/AAAA/wAAAP8tSs2KAAAAA3RSTlOA/wCIZyIsAAAACklEQVR4nGOQAAAAGgAZLYj0NgAAAABJRU5ErkJggg=="],
    ["16-bit PNG", "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABEAYAAABLcMj3AAAAGElEQVR4nGP4/5+BgYGhoYGBAcSC8EAkAHU1CPk5+XdiAAAAAElFTkSuQmCC"],
    ["interlaced PNG", "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAFs5yQiAAAAFElEQVR4nGP4z8DQwMDA8B+M/wMAHnYEfUQ5KiYAAAAASUVORK5CYII="],
  ])("keeps straight alpha in a %s mask", async (_format, image) => {
    expect([...await masked(image)]).toEqual([255, 0, 0, 128, ...GREEN, ...CLEAR]);
  });

  test("keeps the separate alpha plane in a lossy WebP mask", async () => {
    const art = await masked("UklGRoQAAABXRUJQVlA4WAoAAAAQAAAAAgAAAAAAQUxQSAQAAAAAgP8AVlA4IFoAAACQAgCdASoDAAEAAMAWJaheAP4BcAAUxiAPwAAdgAD+7Ch//LUSj3u7Dtx6fmjX9+zduP/0xX/rEi/nf/7hz/Jjv0xX/rEi/nf/7hz/8h+/+VUeNwSQbc6QAAA=");
    expect([art[3], art[7], art[11]]).toEqual([128, 255, 0]);
  });

  test("expands grayscale PNG with alpha into RGBA", async () => {
    const art = await masked("iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAQAAACx6dw/AAAAD0lEQVR4nGNg+O/Q8J8BAAmAAr+a6HP7AAAAAElFTkSuQmCC");
    expect([...art]).toEqual([0, 0, 0, 255, 64, 64, 64, 128, ...CLEAR]);
  });

  test("rejects a truncated WebP instead of drawing a broken mask", async () => {
    await expect(masked("UklGRigAAABXRUJQVlA4TA==")).rejects.toThrow();
  });

  test("clears an opaque screen area, keeping the mask's pixels", async () => {
    const skin = await loadSkin(fromMap(fixtureFiles()));
    expect({ width: skin.width, height: skin.height, display: skin.display }).toEqual({ width: 20, height: 30, display: { x: 5, y: 5, width: 10, height: 20 } });
    for (let y = 5; y < 25; y++) {
      for (let x = 5; x < 15; x++) expect(alpha(skin.art!, 20, x, y)).toBe(x === 5 && y === 5 ? 255 : 0);
    }
    expect(alpha(skin.art!, 20, 2, 2)).toBe(255);
  });

  test("turns the art with the screen: the top bezel goes left at rotation 1", async () => {
    const skin = await loadSkin(fromMap(fixtureFiles()));
    // At rotation 1 the frame is 30×20 with its display (20×10) at (5, 5); scale 2.
    const size = { width: 60, height: 40 }, hole = { x: 10, y: 10, width: 40, height: 20 };
    const image = renderSkin(skin, 1, size, hole);
    for (let y = hole.y; y < hole.y + hole.height; y++) {
      for (let x = hole.x; x < hole.x + hole.width; x++) {
        // The mask pixel, natural (5, 5), lands at (5, 14) of the turned frame: (10–11, 28–29) here.
        const masked = x >= 10 && x < 12 && y >= 28 && y < 30;
        expect(alpha(image, size.width, x, y)).toBe(masked ? 255 : 0);
      }
    }
    expect(rgba(image, size.width, 4, 20)).toEqual([...RED]);
    expect(rgba(image, size.width, 56, 20)).toEqual([...GREY]);
    expect(rgba(image, size.width, 30, 2)).toEqual([...GREY]);
  });

  test("draws a generic frame without art", () => {
    const skin = stockSkin({ width: 1080, height: 2400 });
    expect(skin).toEqual({ width: 1156, height: 2476, display: { x: 38, y: 38, width: 1080, height: 2400 }, cornerRadius: 86 });
    const size = { width: 289, height: 619 }, hole = { x: 10, y: 10, width: 270, height: 600 };
    const image = renderSkin(skin, 0, size, hole);
    expect(alpha(image, size.width, 0, 0)).toBe(0);
    expect(alpha(image, size.width, 4, 309)).toBe(255);
    expect(alpha(image, size.width, 144, 309)).toBe(0);
  });
});

describe("parseCutout", () => {
  const info = (spec: string) => `CutoutPathParserInfo{displayWidth=1080 displayHeight=2400 physicalDisplayWidth=1080 physicalDisplayHeight=2400 density={2.0} cutoutSpec={${spec}}`;
  const bounds = (contour: number[]) => {
    const xs = contour.filter((_, at) => at % 2 === 0), ys = contour.filter((_, at) => at % 2 === 1);
    return [Math.min(...xs), Math.min(...ys), Math.max(...xs), Math.max(...ys)].map(Math.round);
  };

  test("draws a camera hole where the device reports it, turning with the screen", () => {
    // A Pixel 6's: a circle of radius 33 around (540, 64), measured from the left edge.
    const cutout = parseCutout(info("M 507,64 a 33,33 0 1 0 66,0 33,33 0 1 0 -66,0 Z @left"))!;
    expect(bounds(cutout.contours[0]!)).toEqual([507, 31, 573, 97]);
    const skin = stockSkin({ width: 1080, height: 2400 }, 0, cutout);
    const upright = renderSkin(skin, 0, { width: 289, height: 619 }, { x: 10, y: 10, width: 270, height: 600 });
    expect(rgba(upright, 289, 145, 26)).toEqual([0, 0, 0, 255]);
    expect(alpha(upright, 289, 145, 40)).toBe(0);
    expect(alpha(upright, 289, 144, 309)).toBe(0);
    // A quarter turn counterclockwise puts the top edge, and the camera, at the left.
    const turned = renderSkin(skin, 1, { width: 619, height: 289 }, { x: 10, y: 10, width: 600, height: 270 });
    expect(rgba(turned, 619, 26, 144)).toEqual([0, 0, 0, 255]);
    expect(alpha(turned, 619, 309, 26)).toBe(0);
  });

  test("measures from the top centre, in dp when marked, and from the bottom after @bottom", () => {
    const cutout = parseCutout(info("M -10,0 L 10,0 L 10,10 L -10,10 Z @bottom M -5,-4 h 10 v 4 h -10 Z @dp"))!;
    expect(cutout.contours.map(bounds)).toEqual([[520, 0, 560, 20], [530, 2392, 550, 2400]]);
  });

  test("is undefined without a cutout or with a path it cannot read", () => {
    expect(parseCutout(info(""))).toBeUndefined();
    expect(parseCutout(info("M 1,2 X 3"))).toBeUndefined();
    expect(parseCutout("no display")).toBeUndefined();
  });
});

describe("measureMask", () => {
  const width = 400, height = 900;
  /** Whether a pixel is inside the mask's rectangle grown by `grow`, its corners cut to radius 60. */
  const within = (x: number, y: number, grow: number) => {
    const qx = Math.abs(x + 0.5 - width / 2) - (width / 2 + grow - 60), qy = Math.abs(y + 0.5 - height / 2) - (height / 2 + grow - 60);
    return Math.hypot(Math.max(qx, 0), Math.max(qy, 0)) + Math.min(Math.max(qx, qy), 0) <= 60;
  };

  test("measures the corner art's radius and the camera's rectangle", () => {
    // Corner art as in a real mask: a band along each arc that leaves the very corner clear; a camera disc at (200, 40).
    const data = Buffer.alloc(width * height * 4);
    for (let y = 0; y < height; y++) {
      for (let x = 0; x < width; x++) {
        if ((!within(x, y, 0) && within(x, y, 12)) || Math.hypot(x + 0.5 - 200, y + 0.5 - 40) <= 14) data[(y * width + x) * 4 + 3] = 255;
      }
    }
    const shape = measureMask({ width, height, data });
    expect(Math.abs(shape.cornerRadius! - 60)).toBeLessThanOrEqual(4);
    expect(shape.cutout).toEqual({ width, height, contours: [[186, 26, 214, 26, 214, 54, 186, 54]] });
  });

  test("finds no shape in a clear mask", () => {
    expect(measureMask({ width, height, data: Buffer.alloc(width * height * 4) })).toEqual({});
  });
});

describe("shapeMismatch", () => {
  const camera: Cutout = { width: 400, height: 900, contours: [[186, 26, 214, 26, 214, 54, 186, 54]] };
  const reported = (spec: string) => parseCutout(`CutoutPathParserInfo{displayWidth=400 displayHeight=900 physicalDisplayWidth=400 physicalDisplayHeight=900 density={3.0} cutoutSpec={${spec}}}`)!;

  test("names what a plain device lacks of its frame", () => {
    expect(shapeMismatch({ cornerRadius: 60, cutout: camera }, {})).toEqual({ corners: true, cutout: true });
  });

  test("accepts a device that reports the frame's own cutout, whatever its radius", () => {
    expect(cutoutSpec(camera)).toEqual({ path: "M 186,40 a 14,14 0 1 0 28,0 a 14,14 0 1 0 -28,0 Z @left", rect: "M 186,0 h 28 v 54 h -28 Z @left" });
    expect(shapeMismatch({ cornerRadius: 60, cutout: camera }, { cornerRadius: 20, cutout: reported(cutoutSpec(camera).path) })).toEqual({ corners: false, cutout: false });
  });

  test("rejects a cutout somewhere else", () => {
    const elsewhere = reported("M 60,40 a 14,14 0 1 0 28,0 a 14,14 0 1 0 -28,0 Z @left");
    expect(shapeMismatch({ cornerRadius: 60, cutout: camera }, { cornerRadius: 60, cutout: elsewhere })).toEqual({ corners: false, cutout: true });
  });

  test("asks nothing of the device for a frame without a shape", () => {
    expect(shapeMismatch({}, { cutout: camera })).toEqual({ corners: false, cutout: false });
  });
});

describe("roundCorners", () => {
  test("cuts the corners and keeps the colours", () => {
    const data = Buffer.alloc(40 * 40 * 3);
    for (let i = 0; i < data.length; i++) data[i] = i % 251;
    const image = roundCorners({ width: 40, height: 40, data }, 8);
    expect(alpha(image, 40, 0, 0)).toBe(0);
    expect(alpha(image, 40, 39, 39)).toBe(0);
    expect(alpha(image, 40, 20, 20)).toBe(255);
    for (let p = 0; p < 40 * 40; p++) expect([...image.subarray(p * 4, p * 4 + 3)]).toEqual([...data.subarray(p * 3, p * 3 + 3)]);
  });
});

describe("resolveSkin", () => {
  test("uses a matching local skin without the network", async () => {
    const directory = await writeSkin(path.join(await temporary(), "fixture"), fixtureFiles());
    let calls = 0;
    const fetcher: typeof fetch = Object.assign(async () => { calls++; throw new Error("no network"); }, { preconnect: () => {} });
    const skin = await resolveSkin({ width: 10, height: 20, device: "fixture", skins: [directory] }, { cache: await temporary(), fetch: fetcher });
    expect(skin?.width).toBe(20);
    expect(skin?.height).toBe(30);
    expect(calls).toBe(0);
  });

  test("picks the posture whose display matches", async () => {
    const root = await temporary();
    await writeSkin(path.join(root, "fold", "default"), new Map([
      ["layout", Buffer.from(layoutText({ width: 20, height: 21 }, 5, 5))],
      ["back.png", encodePng(30, 31, () => GREY)],
    ]));
    await writeSkin(path.join(root, "fold", "closed"), fixtureFiles());
    const skin = await resolveSkin({ width: 10, height: 20, skins: [path.join(root, "fold")] }, { cache: await temporary(), fetch: throwing });
    expect(skin?.display).toEqual({ x: 5, y: 5, width: 10, height: 20 });
  });

  /** An index whose `fixture` frame has a posture of another shape first, then the fixture under `fixture/closed`. */
  const files = fixtureFiles(), hashes = Object.fromEntries([...files].map(([name, bytes]) => [name, sha256(bytes)]));
  const index: FrameIndex = {
    source: "https://git.test/art",
    frames: [{ id: "fixture", devices: ["fixturecode"], models: ["fixture phone"], variants: [
      { path: "fixture/default", display: { width: 20, height: 21 }, files: hashes },
      { path: "fixture/closed", display: { width: 10, height: 20 }, files: hashes },
    ] }],
  };

  /** Gitiles over the fixture, from memory: base64 file text; `corrupt` serves bytes that do not match their hash. */
  const gitiles = (corrupt = false) => {
    const requested: string[] = [];
    const fetcher: typeof fetch = Object.assign(async (input: string | URL | Request) => {
      const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url);
      requested.push(url.pathname);
      const bytes = url.searchParams.get("format") === "TEXT" && url.pathname.startsWith("/art/fixture/closed/")
        ? files.get(decodeURIComponent(url.pathname.slice("/art/fixture/closed/".length)))
        : undefined;
      if (!bytes) return new Response("", { status: 404 });
      return new Response((corrupt ? Buffer.concat([bytes, Buffer.from("x")]) : bytes).toString("base64"));
    }, { preconnect: () => {} });
    return { fetcher, requested };
  };

  test("downloads the posture of the model's shape, then works from the cache", async () => {
    const cache = await temporary(), model = { width: 10, height: 20, model: "Fixture Phone", skins: [] };
    const { fetcher, requested } = gitiles();
    const skin = await resolveSkin(model, { index, cache, fetch: fetcher });
    expect(skin?.display).toEqual({ x: 5, y: 5, width: 10, height: 20 });
    expect(requested.every(pathname => pathname.startsWith("/art/fixture/closed/"))).toBe(true);
    const again = await resolveSkin(model, { index, cache, fetch: throwing });
    expect(again?.display).toEqual(skin!.display);
    expect(again?.art?.equals(skin!.art!)).toBe(true);
  });

  test("finds a frame by profile id or codename, and none for an unknown device", async () => {
    const { fetcher } = gitiles();
    for (const model of [{ avd: "Fixture" }, { device: "fixturecode" }]) {
      expect(await resolveSkin({ width: 10, height: 20, skins: [], ...model }, { index, cache: await temporary(), fetch: fetcher })).toBeDefined();
    }
    expect(await resolveSkin({ width: 10, height: 20, device: "other", skins: [] }, { index, cache: await temporary(), fetch: fetcher })).toBeUndefined();
  });

  test("refuses a file whose bytes do not match its hash", async () => {
    const cache = await temporary();
    const skin = await resolveSkin({ width: 10, height: 20, device: "fixturecode", skins: [] }, { index, cache, fetch: gitiles(true).fetcher });
    expect(skin).toBeUndefined();
    expect(existsSync(path.join(cache, "blobs")) ? await readdir(path.join(cache, "blobs")) : []).toEqual([]);
  });
});

const pixel6 = path.join(process.env.ANDROID_HOME ?? path.join(os.homedir(), "Library/Android/sdk"), "skins", "pixel_6");
test.skipIf(!existsSync(pixel6))("loads the SDK's Pixel 6 skin", async () => {
  const skin = await loadSkin(name => readFile(path.join(pixel6, name)));
  expect([skin.width, skin.height]).toEqual([1209, 2553]);
  const { x, y, width, height } = skin.display;
  expect(alpha(skin.art!, skin.width, x + width / 2, y + height / 2)).toBe(0);
  expect(alpha(skin.art!, skin.width, x + 540, y + 60)).toBe(255);
});

const pixel9Pro = path.join(path.dirname(pixel6), "pixel_9_pro");
test.skipIf(!existsSync(pixel9Pro))("measures the SDK's Pixel 9 Pro skin", async () => {
  const { measured } = await loadSkin(name => readFile(path.join(pixel9Pro, name)));
  expect(measured!.cornerRadius).toBeGreaterThanOrEqual(160);
  expect(measured!.cornerRadius).toBeLessThanOrEqual(190);
  expect(measured!.cutout!.contours).toHaveLength(1);
  const [left, top, right, , , bottom] = measured!.cutout!.contours[0]!;
  expect(Math.abs((left! + right!) / 2 - 640)).toBeLessThanOrEqual(3);
  expect(Math.abs((top! + bottom!) / 2 - 101.5)).toBeLessThanOrEqual(3);
});

describe("frameArt", () => {
  const model = { width: 2, height: 4, skins: [] };

  test("takes the device's own frame over the model's skin", async () => {
    const own: Skin = { width: 4, height: 6, display: { x: 1, y: 1, width: 2, height: 4 } };
    expect(await frameArt({ skin: async () => own } as unknown as Device, model)).toBe(own);
  });

  test("is undefined when the device's own frame fails", async () => {
    const failing = { skin: async () => { throw new Error("no chrome"); } } as unknown as Device;
    expect(await frameArt(failing, model)).toBeUndefined();
  });
});
