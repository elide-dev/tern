import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { setTimeout as delay } from "node:timers/promises";
import type { Device, DeviceEvents, Frame, Modifiers, ToolbarButton, Wheel } from "../android/display";
import { errorMessage } from "../android/process";
import type { Model, Rotation, Shape, Skin } from "../android/skin";
import { chromeSkin } from "./chrome";
import { COMMAND, keyUsage, OPTION, SHIFT } from "./keys";
import { list, pbcopy, type Simulator } from "./simctl";

/**
 * A booted iOS simulator through the screen helper (elide-tern-ios-screen): it streams the
 * framebuffer and injects touches, keys and buttons over SimulatorKit. Messages from it are
 * `u32le length`, `u8 kind`, payload; commands to it are JSON lines.
 */

export type Hello = { width: number; height: number; rotation: Rotation; cornerRadius?: number; input: boolean; reason?: string };
export type Message = { kind: "hello"; hello: Hello } | { kind: "frame"; frame: Frame } | { kind: "notice"; text: string };

const HELLO = 1, FRAME = 2, NOTICE = 3;
/** Wheel notch to finger travel in view fractions: wheel up drags the content down. */
const DIRECTION: Record<Wheel, [number, number]> = { up: [0, 1], down: [0, -1], left: [1, 0], right: [-1, 0] };
const STEP = 0.02, STEPS = 6, TICK = 8, IDLE_TICKS = 8;

/** Decodes the helper's messages across arbitrary chunk boundaries. */
export class FrameReader {
  private chunks: Buffer[] = [];
  private size = 0;

  push(chunk: Buffer): Message[] {
    this.chunks.push(chunk);
    this.size += chunk.length;
    const messages: Message[] = [];
    while (this.size >= 4) {
      const length = this.take(4, false).readUInt32LE(0);
      if (this.size < 4 + length) break;
      const body = this.take(4 + length, true).subarray(4);
      const message = decode(body);
      if (message) messages.push(message);
    }
    return messages;
  }

  /** The first `count` buffered bytes; consumed (and owned, not a view of a chunk) when `consume`. */
  private take(count: number, consume: boolean): Buffer {
    const first = this.chunks[0]!;
    if (!consume && first.length >= count) return first.subarray(0, count);
    if (consume && first.length === count) {
      this.chunks.shift();
      this.size -= count;
      return first;
    }
    if (consume && first.length > count) {
      this.chunks[0] = first.subarray(count);
      this.size -= count;
      return Buffer.from(first.subarray(0, count));
    }
    const joined = Buffer.concat(this.chunks, this.size);
    if (!consume) { this.chunks = [joined]; return joined.subarray(0, count); }
    this.chunks = joined.length > count ? [joined.subarray(count)] : [];
    this.size -= count;
    return joined.subarray(0, count);
  }
}

function decode(body: Buffer): Message | undefined {
  const kind = body[0], payload = body.subarray(1);
  if (kind === HELLO) return { kind: "hello", hello: JSON.parse(payload.toString("utf8")) as Hello };
  if (kind === NOTICE) return { kind: "notice", text: String(JSON.parse(payload.toString("utf8")).text ?? "") };
  if (kind !== FRAME || payload.length < 12) return undefined;
  const width = payload.readUInt32LE(0), height = payload.readUInt32LE(4), rotation = payload.readUInt32LE(8) as Rotation;
  const data = payload.subarray(12);
  if (data.length !== width * height * 3) return undefined;
  return { kind: "frame", frame: { data, width, height, rotation } };
}

const clamp = (value: number) => Math.min(1, Math.max(0, value));

/** A point of a frame shown at `rotation` (0–1 on both axes) in the unrotated native framebuffer. */
export function nativePoint(u: number, v: number, rotation: Rotation): { x: number; y: number } {
  const [x, y] = rotation === 1 ? [1 - v, u] : rotation === 2 ? [1 - u, 1 - v] : rotation === 3 ? [v, 1 - u] : [u, v];
  return { x: clamp(x), y: clamp(y) };
}

type Point = { x: number; y: number };

export class SimulatorDevice implements Device {
  readonly title: string;
  readonly label: string;
  private child?: ChildProcessWithoutNullStreams;
  private events?: DeviceEvents;
  private hello?: Hello;
  private rotation: Rotation = 0;
  private onFrame?: (frame: Frame | undefined) => void;
  private touching?: Point & { pinch: boolean };
  /** A wheel turned into a drag: its position in view fractions and the steps still to apply. */
  private gesture?: { u: number; v: number; queue: [number, number][]; idle: number; timer: Timer };
  private lastError = "";
  private closed = false;

  static title(name: string, udid: string): string {
    return `${name} · ${udid.slice(0, 8)}`;
  }

  constructor(private readonly simulator: Simulator, private readonly helper: string, private readonly mask?: string, private readonly notice?: string) {
    this.title = this.label = SimulatorDevice.title(simulator.name, simulator.udid);
  }

  async open(events: DeviceEvents): Promise<void> {
    this.events = events;
    const child = this.child = spawn(this.helper, ["--udid", this.simulator.udid, ...this.mask ? ["--mask", this.mask] : []], { stdio: ["pipe", "pipe", "pipe"] });
    const { promise, resolve, reject } = Promise.withResolvers<Hello>();
    const reader = new FrameReader();
    child.stdin?.on("error", () => {}); // A failed spawn has no stdin.
    child.stdout.on("data", (chunk: Buffer) => {
      for (const message of reader.push(chunk)) {
        if (message.kind === "hello") resolve(message.hello);
        else if (message.kind === "notice") this.events?.status(message.text);
        else {
          this.rotation = message.frame.rotation;
          this.onFrame?.(message.frame);
        }
      }
    });
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (text: string) => {
      const line = text.split("\n").map(item => item.trim()).filter(Boolean).at(-1);
      if (line) this.lastError = line;
    });
    child.once("error", error => reject(new Error(`Cannot run ${this.helper}: ${errorMessage(error)}`)));
    child.once("close", () => {
      reject(new Error(this.lastError || "The simulator screen did not start."));
      this.child = undefined;
      if (!this.hello) return;
      this.stopGesture();
      if (this.closed) events.stop();
      else events.stop(this.lastError ? `The simulator connection ended: ${this.lastError}` : "The simulator connection ended.");
    });
    const timer = setTimeout(() => reject(new Error(this.lastError || "The simulator screen did not start.")), 15_000);
    try {
      this.hello = await promise;
    } catch (error) {
      if (child.pid !== undefined) child.kill("SIGKILL");
      else this.child = undefined;
      throw error;
    } finally {
      clearTimeout(timer);
    }
    this.rotation = this.hello.rotation;
    if (!this.hello.input && this.hello.reason) events.status(this.hello.reason);
    if (this.notice) events.status(this.notice);
  }

  private send(command: Record<string, unknown>): void {
    const stdin = this.child?.stdin;
    if (stdin && !stdin.writableEnded) stdin.write(`${JSON.stringify(command)}\n`);
  }

  stream(width: number, height: number, onFrame: (frame: Frame | undefined) => void): void {
    this.onFrame = onFrame;
    this.send({ cmd: "stream", width, height });
  }

  private contact(phase: "down" | "move" | "up", at: Point, pinch: boolean): void {
    // Alt+drag adds a second finger mirrored through the screen's center: pinch and rotate.
    this.send({ cmd: "touch", phase, x: at.x, y: at.y, ...pinch ? { x2: 1 - at.x, y2: 1 - at.y } : {} });
  }

  touch(phase: "down" | "move" | "up", u: number, v: number, pinch: boolean): void {
    const at = nativePoint(u, v, this.rotation);
    if (phase === "down") {
      this.stopGesture();
      this.touching = { ...at, pinch };
      this.contact("down", at, pinch);
      return;
    }
    const touching = this.touching;
    if (!touching) return;
    if (phase === "up") { this.contact("up", at, touching.pinch); this.touching = undefined; return; }
    if (at.x === touching.x && at.y === touching.y) return;
    this.touching = { ...at, pinch: touching.pinch };
    this.contact("move", at, touching.pinch);
  }

  /** iOS has no wheel input: notches become one paced drag that ends once they stop coming. */
  scroll(u: number, v: number, wheel: Wheel): void {
    if (this.touching) return;
    if (!this.gesture) {
      this.gesture = { u, v, queue: [], idle: 0, timer: setInterval(() => this.tick(), TICK) };
      this.contact("down", nativePoint(u, v, this.rotation), false);
    }
    const [du, dv] = DIRECTION[wheel];
    for (let i = 0; i < STEPS; i++) this.gesture.queue.push([du * STEP, dv * STEP]);
  }

  private tick(): void {
    const gesture = this.gesture!;
    const step = gesture.queue.shift();
    if (!step) {
      if (++gesture.idle >= IDLE_TICKS) this.stopGesture();
      return;
    }
    gesture.idle = 0;
    const u = gesture.u + step[0], v = gesture.v + step[1];
    if (u < 0.03 || u > 0.97 || v < 0.03 || v > 0.97) { this.stopGesture(); return; }
    gesture.u = u;
    gesture.v = v;
    this.contact("move", nativePoint(u, v, this.rotation), false);
  }

  private stopGesture(): void {
    const gesture = this.gesture;
    if (!gesture) return;
    clearInterval(gesture.timer);
    this.gesture = undefined;
    this.contact("up", nativePoint(gesture.u, gesture.v, this.rotation), false);
  }

  /**
   * Every key goes as a whole press with its modifiers. Ctrl sends Command: a Mac's Cmd shortcuts
   * never reach a terminal pane, so Ctrl stands in for them.
   */
  key(name: string, { ctrl, alt, shift }: Modifiers): void {
    const found = keyUsage(name);
    if (!found) {
      if ([...name].length === 1) this.paste(name);
      return;
    }
    const modifiers = [
      ...ctrl ? [COMMAND] : [], ...alt ? [OPTION] : [],
      ...found.shift || (shift && (name.length > 1 || ctrl || alt)) ? [SHIFT] : [],
    ];
    this.send({ cmd: "key", usage: found.usage, modifiers });
  }

  paste(text: string): void {
    pbcopy(this.simulator.udid, text).then(
      () => this.send({ cmd: "key", usage: keyUsage("v")!.usage, modifiers: [COMMAND] }),
      error => this.events?.status(`Paste failed: ${errorMessage(error)}`),
    );
  }

  press(button: ToolbarButton): void {
    switch (button) {
      case "home": this.send({ cmd: "button", name: "home" }); break;
      case "recents":
        this.send({ cmd: "button", name: "home" });
        setTimeout(() => this.send({ cmd: "button", name: "home" }), 150);
        break;
      case "power": this.send({ cmd: "button", name: "lock" }); break;
      case "volume-up": case "volume-down": this.send({ cmd: "button", name: button }); break;
      case "rotate-left": this.send({ cmd: "rotate", rotation: (this.rotation + 1) % 4 }); break;
      case "rotate-right": this.send({ cmd: "rotate", rotation: (this.rotation + 3) % 4 }); break;
      case "back": break;
    }
  }

  async ended(waiting: () => boolean): Promise<string | undefined> {
    for (const deadline = Date.now() + 15_000; waiting() && Date.now() < deadline; await delay(500)) {
      try {
        const simulator = (await list()).simulators.find(item => item.udid === this.simulator.udid);
        if (simulator?.state !== "Booted") return `${this.simulator.name} shut down.`;
      } catch {
        // simctl is busy or gone; try again until the deadline.
      }
    }
    return undefined;
  }

  /** The framebuffer's size; no model names, so the view draws its generic frame without fetching art. */
  model(): Model {
    return { width: this.hello!.width, height: this.hello!.height, skins: [] };
  }

  async shape(): Promise<Shape> {
    this.send({ cmd: "mask", on: true });
    return this.hello?.cornerRadius ? { cornerRadius: this.hello.cornerRadius } : {};
  }

  /** The device type's own frame, rendered from Xcode's DeviceKit chrome. */
  skin(): Promise<Skin | undefined> {
    return chromeSkin(this.simulator.typeIdentifier, this.helper);
  }

  async close(): Promise<void> {
    this.closed = true;
    if (this.touching) { this.contact("up", this.touching, this.touching.pinch); this.touching = undefined; }
    this.stopGesture();
    const child = this.child;
    if (!child) return;
    const { promise: exited, resolve } = Promise.withResolvers<void>();
    child.once("close", () => resolve());
    this.send({ cmd: "close" });
    child.stdin.end();
    await Promise.race([exited, delay(500)]);
    if (this.child) child.kill("SIGKILL");
  }
}
