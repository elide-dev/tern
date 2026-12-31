import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { whichExecutable } from "./elide";
import type { Device, DeviceEvents, Frame, Modifiers, Wheel, ToolbarButton } from "./display";
import { EmulatorClient, Proto, bytes, decode, iniValues, nested, number, type Endpoint, type Fields } from "./grpc";
import { readShape } from "./mirror";
import { run } from "./process";
import { cutoutSpec, shapeMismatch, type Model, type Rotation, type Shape } from "./skin";

/**
 * An emulator started by this helper, over its token-authenticated gRPC endpoint: frames come from
 * the screenshot stream, input goes through the ordered input stream (or unary calls without it).
 */

const HARDWARE: Partial<Record<ToolbarButton, string>> = {
  back: "GoBack", home: "GoHome", recents: "AppSwitch", power: "Power", "volume-down": "AudioVolumeDown", "volume-up": "AudioVolumeUp",
};
/** Image rotation (Rotation.SkinRotation) to the physical-model z angle the emulator window uses. */
const ANGLES = [0, 90, 180, -90];
const PRINTABLE = /^[\x20-\x7e]$/;
const WHEEL: Record<Wheel, [number, number]> = { up: [0, 120], down: [0, -120], left: [120, 0], right: [-120, 0] };

const keyEvent = (key: string, type: "down" | "up" | "press") =>
  new Proto().int(2, type === "down" ? 0 : type === "up" ? 1 : 2).string(4, key);
const textEvent = (text: string) => new Proto().int(2, 2).string(5, text);

export class EmulatorDevice implements Device {
  readonly title: string;
  readonly label: string;
  private client?: EmulatorClient;
  private input?: { send(message: Proto): void; end(): void };
  private events?: DeviceEvents;
  private native = { width: 0, height: 0 };
  /** Rotation of the latest frame; touches stay in the native (portrait) display space. */
  private rotation = 0;
  private touching?: { x: number; y: number; pinch: boolean };
  private cancelStream?: () => void;
  private readonly keyboard: boolean;
  /** Aborted by `close`: the adb commands in flight end with it. */
  private readonly closing = new AbortController();
  /** The running device's hardware-qemu.ini and its AVD's config.ini; empty when unreadable. */
  private readonly hardware: Map<string, string>;
  private readonly config: Map<string, string>;

  constructor(private readonly endpoint: Endpoint) {
    this.title = endpoint.name ?? endpoint.serial;
    this.label = endpoint.name ? `${endpoint.name} · ${endpoint.serial}` : endpoint.serial;
    const ini = (name: string) => {
      try { return endpoint.directory ? iniValues(readFileSync(path.join(endpoint.directory, name), "utf8")) : new Map<string, string>(); } catch { return new Map<string, string>(); }
    };
    this.hardware = ini("hardware-qemu.ini");
    this.config = ini("config.ini");
    // The emulator writes the running device's hardware here; without hw.keyboard the guest has no
    // keyboard device and silently drops every key event, Back, Home and Power included.
    this.keyboard = !/^(false|no)$/.test(this.hardware.get("hw.keyboard") ?? "");
  }

  /** The hardware profile, and the skin directories that may hold its frame art. */
  model(): Model {
    const avd = this.hardware.get("hw.device.name") || undefined, sdk = this.hardware.get("android.sdk.root");
    const skin = this.config.get("skin.path");
    const skins = [...skin && path.isAbsolute(skin) ? [skin] : [], ...sdk && avd ? [path.join(sdk, "skins", avd)] : []];
    return { ...this.native, avd, skins };
  }

  async open(events: DeviceEvents): Promise<void> {
    this.events = events;
    const client = this.client = new EmulatorClient(this.endpoint, error => events.stop(error ? `Lost the emulator connection: ${error.message}` : undefined));
    this.input = client.publish("streamInputEvent", error => {
      // Emulators without the ordered input stream still take unary touch, mouse and key events.
      this.input = undefined;
      if (error) events.status(`Input stream unavailable (${error.message}); using single events.`);
    });
    // DisplayConfigurations.displays; display 0 omits its id field.
    const configurations = await client.unary("getDisplayConfigurations");
    const primary = (configurations.get(1) ?? []).flatMap(value => Buffer.isBuffer(value) ? [decode(value)] : [])
      .find(fields => number(fields, 5) === 0);
    if (primary) this.native = { width: number(primary, 1), height: number(primary, 2) };
    if (!this.native.width || !this.native.height) throw new Error("The emulator reported no display size.");
  }

  stream(width: number, height: number, onFrame: (frame: Frame | undefined) => void): void {
    this.cancelStream?.();
    // RGB888 at the pane's pixel size: the emulator scales, keeping the device aspect ratio.
    this.cancelStream = this.client!.subscribe("streamScreenshot", new Proto().int(1, 2).int(3, width).int(4, height), (image: Fields) => {
      const format = nested(image, 1);
      const frameWidth = number(format, 3), frameHeight = number(format, 4), data = bytes(image, 4);
      if (!frameWidth || !frameHeight) { onFrame(undefined); return; }
      if (data.length !== frameWidth * frameHeight * 3) return;
      this.rotation = number(nested(format, 2), 1);
      onFrame({ data, width: frameWidth, height: frameHeight, rotation: this.rotation as Rotation });
    }, error => this.events!.stop(error ? `Screen stream ended: ${error.message}` : undefined));
  }

  private send(field: 1 | 2 | 3 | 6, event: Proto): void {
    if (field === 1 && !this.keyboard) {
      this.events!.status(`No keyboard input: set hw.keyboard = yes for ${this.title} and restart it.`);
      return;
    }
    if (this.input) { this.input.send(new Proto().message(field, event)); return; }
    const method = field === 1 ? "sendKey" : field === 2 ? "sendTouch" : field === 3 ? "sendMouse" : undefined;
    if (method) this.client!.unary(method, event).catch(error => this.events!.status(`Input failed: ${error.message}`));
  }

  /** A point of the latest frame (0–1 on both axes) in native display coordinates. */
  private point(u: number, v: number) {
    const { width: w, height: h } = this.native;
    const r = this.rotation;
    const ix = u * (r % 2 ? h : w), iy = v * (r % 2 ? w : h);
    const [x, y] = r === 1 ? [w - iy, ix] : r === 2 ? [w - ix, h - iy] : r === 3 ? [iy, h - ix] : [ix, iy];
    return { x: Math.min(w - 1, Math.max(0, Math.round(x))), y: Math.min(h - 1, Math.max(0, Math.round(y))) };
  }

  private contact(x: number, y: number, pressure: number, pinch: boolean): void {
    const event = new Proto().message(1, new Proto().int(1, x).int(2, y).int(3, 1).int(4, pressure).int(7, 1));
    // Alt+drag adds a second finger mirrored through the screen's center: pinch and rotate.
    if (pinch) event.message(1, new Proto().int(1, this.native.width - 1 - x).int(2, this.native.height - 1 - y).int(3, 2).int(4, pressure).int(7, 1));
    this.send(2, event);
  }

  touch(phase: "down" | "move" | "up", u: number, v: number, pinch: boolean): void {
    const at = this.point(u, v);
    if (phase === "down") { this.touching = { ...at, pinch }; this.contact(at.x, at.y, 1, pinch); return; }
    const touching = this.touching;
    if (!touching) return;
    if (phase === "up") { this.contact(at.x, at.y, 0, touching.pinch); this.touching = undefined; return; }
    if (at.x === touching.x && at.y === touching.y) return;
    this.touching = { ...at, pinch: touching.pinch };
    this.contact(at.x, at.y, 1, touching.pinch);
  }

  scroll(u: number, v: number, wheel: Wheel): void {
    // Android scrolls under its mouse pointer, so move it there first. 120 = one wheel notch.
    const at = this.point(u, v);
    this.send(3, new Proto().int(1, at.x).int(2, at.y));
    const [dx, dy] = WHEEL[wheel];
    this.send(6, new Proto().int(1, dx).int(2, dy));
  }

  /**
   * Every key goes as a whole press with its modifiers. Terminals that report no releases (Tern
   * among them) would otherwise leave a key down, which the device auto-repeats.
   */
  key(name: string, { ctrl, alt, shift }: Modifiers): void {
    // Characters arrive already shifted and the emulator adds Shift itself; named keys need it.
    const shifted = shift && name.length > 1;
    if (ctrl) this.send(1, keyEvent("Control", "down"));
    if (alt) this.send(1, keyEvent("Alt", "down"));
    if (shifted) this.send(1, keyEvent("Shift", "down"));
    this.send(1, name.length === 1 && !PRINTABLE.test(name) ? textEvent(name) : keyEvent(name, "press"));
    if (shifted) this.send(1, keyEvent("Shift", "up"));
    if (alt) this.send(1, keyEvent("Alt", "up"));
    if (ctrl) this.send(1, keyEvent("Control", "up"));
  }

  paste(text: string): void {
    // ClipData carries any Unicode text; Ctrl+V pastes it into the focused field.
    this.client!.unary("setClipboard", new Proto().string(1, text)).then(() => {
      this.send(1, keyEvent("Control", "down")); this.send(1, keyEvent("v", "press")); this.send(1, keyEvent("Control", "up"));
    }, error => this.events!.status(`Paste failed: ${error.message}`));
  }

  press(button: ToolbarButton): void {
    const key = HARDWARE[button];
    if (key) { this.send(1, keyEvent(key, "press")); return; }
    const angle = ANGLES[this.rotation]! + (button === "rotate-left" ? 90 : -90);
    const z = angle > 180 ? angle - 360 : angle <= -180 ? angle + 360 : angle;
    this.client!.unary("setPhysicalModel", new Proto().int(1, 1).message(3, new Proto().floats(1, [0, 0, z])))
      .catch(error => this.events!.status(`Rotation failed: ${error.message}`));
  }

  private alive(): boolean {
    try { process.kill(this.endpoint.pid, 0); return true; } catch { return false; }
  }

  async ended(waiting: () => boolean): Promise<string | undefined> {
    // A stopping emulator drops gRPC before its process exits, which may first save a snapshot.
    for (const deadline = Date.now() + 15_000; waiting() && this.alive() && Date.now() < deadline;) await delay(200);
    return this.alive() ? undefined : `${this.title} stopped.`;
  }

  /**
   * Turns on the system image's emulation overlays for this hardware profile, as the emulator
   * does when it shows the profile's skin in its own window: the device then lays out around
   * the frame's rounded corners and camera cutout. Returns the shape it then reports.
   * Where that still disagrees with `frame` (the image has no overlay for the profile), an
   * overlay with the frame's own cutout is fabricated, which takes a rooted image. A corner
   * radius cannot be added: `cmd overlay fabricate` takes strings and integers, no dimensions.
   */
  async shape(frame?: Shape): Promise<Shape> {
    const sdk = this.hardware.get("android.sdk.root");
    const adb = sdk ? path.join(sdk, "platform-tools", "adb") : whichExecutable("adb");
    if (!adb || !existsSync(adb)) return undefined;
    const serial = this.endpoint.serial, signal = this.closing.signal;
    const shell = (command: string, timeout: number) => run(adb, ["-s", serial, "shell", command], { timeout, signal });
    // A starting emulator takes overlay commands once it has booted.
    await shell('while [ "$(getprop sys.boot_completed)" != 1 ]; do sleep 1; done', 180_000);
    const profile = this.hardware.get("hw.device.name");
    let changed = false;
    if (profile) {
      const own = [`com.android.internal.emulation.${profile}`, `com.android.systemui.emulation.${profile}`];
      const listed = [...(await shell("cmd overlay list", 10_000)).matchAll(/^\s*\[([ x])\]\s+(com\.android\.(?:internal|systemui)\.emulation\.\S+)/gm)]
        .map(([, state, name]) => ({ on: state === "x", name: name!, wanted: own.includes(name!) }));
      // One profile's overlays at a time; images without this profile's are left as they are.
      const commands = listed.some(item => item.name === own[0])
        ? listed.filter(item => item.on !== item.wanted).map(item => `cmd overlay ${item.wanted ? "enable" : "disable"} --user current ${item.name}`)
        : [];
      if (commands.length) {
        await shell(commands.join("; "), 30_000);
        changed = true;
      }
    }
    // The display reports the new shape once the overlay applies.
    let shape = await readShape(adb, serial, {}, signal);
    for (let attempt = 0; changed && !shape.cornerRadius && !shape.cutout && attempt < 10; attempt++) {
      await delay(300);
      shape = await readShape(adb, serial, {}, signal);
    }
    if (!frame) return shape;
    let wrong = shapeMismatch(frame, shape);
    if (wrong.cutout) {
      // Overlay name to `cmd overlay fabricate` arguments; a typed value is its numeric type and data.
      const tag = (profile ?? "device").replaceAll(/\W/g, "_"), spec = cutoutSpec(frame.cutout!);
      const wanted = new Map([
        [`tern_${tag}_cutout`, `android:string/config_mainBuiltInDisplayCutout string '${spec.path}'`],
        [`tern_${tag}_cutout_rect`, `android:string/config_mainBuiltInDisplayCutoutRectApproximation string '${spec.rect}'`],
        // TYPE_INT_BOOLEAN (0x12), true.
        [`tern_${tag}_cutout_fill`, "android:bool/config_fillMainBuiltInDisplayCutout 0x12 0xffffffff"],
      ]);
      const enabled = new Map([...(await shell("cmd overlay list", 10_000)).matchAll(/^\s*\[([ x])\]\s+(\S+)/gm)].map(([, state, name]) => [name!, state === "x"]));
      const commands = [
        // Names are per profile and their values follow from its skin: an overlay that exists is reused.
        ...[...wanted].filter(([name]) => !enabled.has(`com.android.shell:${name}`)).map(([name, value]) => `su 0 cmd overlay fabricate --target android --name ${name} ${value}`),
        // A generic cutout would fight the frame's.
        ...[...enabled].filter(([name, on]) => on && name.startsWith("com.android.internal.display.cutout.emulation.")).map(([name]) => `cmd overlay disable --user current ${name}`),
        ...[...wanted.keys()].filter(name => !enabled.get(`com.android.shell:${name}`)).map(name => `cmd overlay enable --user current com.android.shell:${name}`),
      ];
      try {
        await shell(commands.join(" && "), 30_000);
      } catch {
        // A closing view cancels the command; that says nothing about the image.
        if (!signal.aborted) this.events?.status("The frame hides part of the screen: this system image has no overlay for its device profile and does not allow adding one (no root).");
        return shape;
      }
      for (let attempt = 0; wrong.cutout && attempt < 10 && !signal.aborted; attempt++) {
        if (attempt) await delay(300);
        shape = await readShape(adb, serial, {}, signal);
        wrong = shapeMismatch(frame, shape);
      }
    }
    if ((wrong.corners || wrong.cutout) && !signal.aborted) {
      const missing = wrong.corners && wrong.cutout ? "rounded corners or camera cutout" : wrong.corners ? "rounded corners" : "camera cutout";
      this.events?.status(`The device does not report its frame's ${missing}; the frame may hide part of the screen.`);
    }
    return shape;
  }

  async close(): Promise<void> {
    this.closing.abort();
    if (this.touching) { this.contact(this.touching.x, this.touching.y, 0, this.touching.pinch); this.touching = undefined; }
    this.cancelStream?.();
    this.input?.end();
    // Lets pending input reach the emulator before the connection closes.
    await delay(100);
    this.client?.close();
  }
}
