import { expect, test } from "bun:test";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { Frame } from "../android/display";
import { MirroredDevice } from "../android/mirror";

// Like a static screen, each recording stays open after its first update.
const adb = `#!/bin/sh
case "$3 $4" in
  'get-state ') echo device;;
  'shell getprop'*) printf 'Acme\\nPhone\\n35\\nphone\\n';;
  'shell dumpsys'*) echo 'orientation=1 logicalFrame=Rect(0, 0 - 8, 8)';;
  'shell ') exec /bin/cat > "$0.input";;
  'shell -T')
    case "$5" in
      *h264*)
        if [ ! -f "$0.video" ]; then echo 'unsupported size' >&2; exit 1; fi
        /bin/cat "$0.video";;
      *frames*) /bin/cat "$0.raw";;
    esac
    exec /bin/sleep 10;;
  *) exit 2;;
esac
`;

async function mirror(decoder: string, check: (device: MirroredDevice, adb: string, statuses: string[]) => Promise<void>) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "mirror test-"));
  const tool = path.join(dir, "adb");
  try {
    await writeFile(tool, adb, { mode: 0o755 });
    await writeFile(path.join(dir, "ffmpeg"), `#!/bin/sh\n${decoder}\n`, { mode: 0o755 });
    const device = await MirroredDevice.connect(tool, "phone", { PATH: dir });
    const statuses: string[] = [];
    const stopped = Promise.withResolvers<never>();
    // A missing delimiter leaves both children waiting on live pipes. Bound that failure so we can reap them.
    const timer = setTimeout(() => stopped.reject(new Error("No frame while screenrecord was idle")), 3000);
    try {
      await device.open({ status: text => statuses.push(text), stop: reason => stopped.reject(new Error(reason)) });
      await Promise.race([check(device, tool, statuses), stopped.promise]);
    } finally {
      clearTimeout(timer);
      await device.close();
    }
  } finally {
    await rm(dir, { force: true, recursive: true });
  }
}

function firstFrame(device: MirroredDevice, size: number): Promise<Frame> {
  const { promise, resolve } = Promise.withResolvers<Frame>();
  device.stream(size, size, frame => { if (frame) resolve(frame); });
  return promise;
}

test("an idle H.264 stream delivers its last unit without waiting for another update", async () => {
  // The fixture decoder outputs one 8×8 RGB frame only once the delimiter completes it.
  await mirror("exec /bin/cat", async (device, tool) => {
    const video = Buffer.alloc(8 * 8 * 3 - 6, 0xff);
    await writeFile(`${tool}.video`, video);
    const frame = await firstFrame(device, 8);
    expect(frame.data).toEqual(Buffer.concat([video, Buffer.from([0, 0, 0, 1, 9, 0xf0])]));
    expect(frame.rotation).toBe(1);
  });
});

test("a rejected encoder falls back to padded raw RGB and close drains queued input", async () => {
  await mirror("exec /bin/cat", async (device, tool, statuses) => {
    const bytes = Buffer.alloc(36);
    [32, 2, 2, 8, 3].forEach((word, i) => bytes.writeUInt32LE(word, i * 4));
    bytes.set([255, 0, 128, 1, 2, 3, 9, 9, 4, 5, 6, 7, 8, 9, 9, 9], 20);
    await writeFile(`${tool}.raw`, bytes);
    const frame = await firstFrame(device, 2);
    expect(statuses.join("\n")).toContain("unsupported size");
    expect(frame.data).toEqual(Buffer.from([255, 0, 128, 1, 2, 3, 4, 5, 6, 7, 8, 9]));
    device.press("home");
    device.paste("a b");
    await device.close();
    expect(await readFile(`${tool}.input`, "utf8")).toBe("input keyevent KEYCODE_HOME\ninput text 'a%sb'\n");
  });
});

test("a failed decoder reports its last diagnostic while adb is still running", async () => {
  await expect(mirror("printf 'bad stream' >&2; exit 1", async (device, tool) => {
    await writeFile(`${tool}.video`, Buffer.from([0, 0, 1, 0x65]));
    await firstFrame(device, 8);
  })).rejects.toThrow("bad stream");
});
