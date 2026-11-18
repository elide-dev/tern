import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { keyUsage, SHIFT } from "../ios/keys";
import { FrameReader, nativePoint, SimulatorDevice, type Message } from "../ios/simulator";

const message = (kind: number, payload: Buffer) => {
  const head = Buffer.alloc(5);
  head.writeUInt32LE(payload.length + 1, 0);
  head[4] = kind;
  return Buffer.concat([head, payload]);
};
const frame = (width: number, height: number, rotation: number, fill: number) => {
  const head = Buffer.alloc(12);
  head.writeUInt32LE(width, 0);
  head.writeUInt32LE(height, 4);
  head.writeUInt32LE(rotation, 8);
  return message(2, Buffer.concat([head, Buffer.alloc(width * height * 3, fill)]));
};

describe("FrameReader", () => {
  const stream = Buffer.concat([
    message(1, Buffer.from(JSON.stringify({ width: 4, height: 6, rotation: 0, cornerRadius: 2, input: true }))),
    frame(2, 3, 0, 7),
    frame(3, 2, 1, 9),
  ]);
  const expected: Message[] = [
    { kind: "hello", hello: { width: 4, height: 6, rotation: 0, cornerRadius: 2, input: true } },
    { kind: "frame", frame: { data: Buffer.alloc(18, 7), width: 2, height: 3, rotation: 0 } },
    { kind: "frame", frame: { data: Buffer.alloc(18, 9), width: 3, height: 2, rotation: 1 } },
  ];

  test("decodes the same messages wherever the stream is split", () => {
    for (let split = 0; split <= stream.length; split++) {
      const reader = new FrameReader();
      expect([...reader.push(stream.subarray(0, split)), ...reader.push(stream.subarray(split))]).toEqual(expected);
    }
  });

  test("decodes a stream arriving one byte at a time", () => {
    const reader = new FrameReader();
    const messages: Message[] = [];
    for (let i = 0; i < stream.length; i++) messages.push(...reader.push(stream.subarray(i, i + 1)));
    expect(messages).toEqual(expected);
  });
});

test("nativePoint maps a rotated frame's point to the unrotated framebuffer", () => {
  expect(nativePoint(0.25, 0.1, 0)).toEqual({ x: 0.25, y: 0.1 });
  expect(nativePoint(0.25, 0.1, 1)).toEqual({ x: 0.9, y: 0.25 });
  expect(nativePoint(0.25, 0.1, 2)).toEqual({ x: 0.75, y: 0.9 });
  expect(nativePoint(0.25, 0.1, 3)).toEqual({ x: 0.1, y: 0.75 });
  expect(nativePoint(-0.5, 1.5, 0)).toEqual({ x: 0, y: 1 });
});

test("keyUsage", () => {
  expect(keyUsage("A")).toEqual({ usage: 0x04, shift: true });
  expect(keyUsage("?")).toEqual({ usage: 0x38, shift: true });
  expect(keyUsage("ArrowLeft")).toEqual({ usage: 0x50, shift: false });
  expect(keyUsage("é")).toBeUndefined();
});

describe("SimulatorDevice", () => {
  // A stand-in for elide-tern-ios-screen: says hello, then echoes every command back as a notice.
  const directory = mkdtempSync(path.join(os.tmpdir(), "ios-simulator-"));
  const helper = path.join(directory, "helper");
  writeFileSync(helper, `#!${process.execPath}
const out = (kind, text) => {
  const payload = Buffer.from(text), head = Buffer.alloc(5);
  head.writeUInt32LE(payload.length + 1, 0);
  head[4] = kind;
  process.stdout.write(Buffer.concat([head, payload]));
};
out(1, JSON.stringify({ width: 100, height: 200, rotation: 0, cornerRadius: 12, input: true }));
for await (const line of console) {
  out(3, JSON.stringify({ text: line }));
  if (JSON.parse(line).cmd === "close") process.exit(0);
}
`);
  chmodSync(helper, 0o755);
  afterAll(() => rmSync(directory, { recursive: true, force: true }));

  const open = async () => {
    const simulator = {
      udid: "AAAAAAAA-1111-1111-1111-111111111111", name: "Test", state: "Booted",
      runtime: "iOS 26.0", runtimeIdentifier: "", type: "iPhone 16", typeIdentifier: "",
    };
    const device = new SimulatorDevice(simulator, helper);
    const commands: Record<string, any>[] = [];
    let stopped: string | undefined | null = null;
    let waiter: { until: () => boolean; resolve: () => void } | undefined;
    await device.open({
      status: text => { commands.push(JSON.parse(text)); if (waiter?.until()) waiter.resolve(); },
      stop: reason => { stopped = reason; },
    });
    /** Resolves once the helper has echoed commands satisfying `until`. */
    const echoed = (until: () => boolean) => {
      const { promise, resolve } = Promise.withResolvers<void>();
      waiter = { until, resolve };
      if (until()) resolve();
      return promise;
    };
    return { device, commands, echoed, stopped: () => stopped };
  };

  test("a wheel notch becomes one paced drag", async () => {
    const { device, commands, echoed } = await open();
    expect(device.title).toBe("Test · AAAAAAAA");
    device.scroll(0.5, 0.5, "up");
    const touches = () => commands.filter(command => command.cmd === "touch");
    await echoed(() => touches().at(-1)?.phase === "up");
    expect(touches().map(command => command.phase)).toEqual(["down", "move", "move", "move", "move", "move", "move", "up"]);
    touches().forEach((command, index) => {
      expect(command.x).toBeCloseTo(0.5);
      expect(command.y).toBeCloseTo(0.5 + 0.02 * Math.min(index, 6));
    });
    await device.close();
  });

  test("App Switcher presses Home twice; Ctrl+Shift keys add Command and Shift", async () => {
    const { device, commands, echoed, stopped } = await open();
    device.press("recents");
    device.key("Tab", { ctrl: true, alt: false, shift: true });
    const buttons = () => commands.filter(command => command.cmd === "button");
    await echoed(() => buttons().length === 2);
    expect(buttons()).toEqual([{ cmd: "button", name: "home" }, { cmd: "button", name: "home" }]);
    expect(commands.find(command => command.cmd === "key")).toEqual({ cmd: "key", usage: 0x2b, modifiers: [0xe3, SHIFT] });
    expect(await device.shape()).toEqual({ cornerRadius: 12 });
    await device.close();
    expect(stopped()).toBeUndefined();
  });
});
