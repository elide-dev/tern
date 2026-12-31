import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { readdir, readFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { readRecords } from "./mirror";
import { errorMessage } from "./process";

/** Protobuf wire encoding for the few EmulatorController messages the display uses. */
export class Proto {
  private bytes: number[] = [];
  private varint(value: number): void {
    // Negative int32 values are ten-byte two's complement varints.
    let n = value < 0 ? BigInt.asUintN(64, BigInt(value)) : BigInt(value);
    while (n > 127n) { this.bytes.push(Number(n & 127n) | 128); n >>= 7n; }
    this.bytes.push(Number(n));
  }
  int(field: number, value: number): this {
    if (value) { this.varint(field << 3); this.varint(value); }
    return this;
  }
  bytesField(field: number, value: Uint8Array): this {
    this.varint((field << 3) | 2); this.varint(value.length);
    for (const byte of value) this.bytes.push(byte);
    return this;
  }
  string(field: number, value: string): this {
    return value ? this.bytesField(field, Buffer.from(value, "utf8")) : this;
  }
  message(field: number, value: Proto): this {
    return this.bytesField(field, value.finish());
  }
  floats(field: number, values: number[]): this {
    const packed = Buffer.alloc(values.length * 4);
    values.forEach((value, index) => packed.writeFloatLE(value, index * 4));
    return this.bytesField(field, packed);
  }
  finish(): Buffer { return Buffer.from(this.bytes); }
}

export type Fields = Map<number, (number | Buffer)[]>;

export function decode(message: Buffer): Fields {
  const fields: Fields = new Map();
  let offset = 0;
  const varint = () => {
    let result = 0, scale = 1;
    for (;;) {
      if (offset >= message.length) throw new Error("Truncated protobuf varint.");
      const byte = message[offset++]!;
      result += (byte & 127) * scale;
      if (byte < 128) return result;
      scale *= 128;
    }
  };
  while (offset < message.length) {
    const key = varint();
    const field = Math.floor(key / 8);
    let value: number | Buffer;
    switch (key & 7) {
      case 0: value = varint(); break;
      case 1: value = message.readDoubleLE(offset); offset += 8; break;
      case 2: { const length = varint(); value = message.subarray(offset, offset + length); offset += length; break; }
      case 5: value = message.readFloatLE(offset); offset += 4; break;
      default: throw new Error(`Unsupported protobuf wire type ${key & 7}.`);
    }
    if (offset > message.length) throw new Error("Truncated protobuf field.");
    const values = fields.get(field);
    if (values) values.push(value); else fields.set(field, [value]);
  }
  return fields;
}

export const number = (fields: Fields, field: number) => (fields.get(field)?.at(-1) as number | undefined) ?? 0;
export const nested = (fields: Fields, field: number) => {
  const value = fields.get(field)?.at(-1);
  return Buffer.isBuffer(value) ? decode(value) : new Map() as Fields;
};
export const bytes = (fields: Fields, field: number) => {
  const value = fields.get(field)?.at(-1);
  return Buffer.isBuffer(value) ? value : Buffer.alloc(0);
};

/** An emulator's own advertisement; `port` and `token` are present only with token-authenticated gRPC. */
export type Advertisement = { serial: string; name?: string; directory?: string; pid: number; port?: number; token?: string };
export type Endpoint = Advertisement & { port: number; token: string };

/** The emulator advertises each instance in pid_<PID>.ini; this mirrors its own lookup per platform. */
function discoveryDirectory(): string {
  if (process.platform === "darwin") return path.join(os.homedir(), "Library/Caches/TemporaryItems/avd/running");
  if (process.env.XDG_RUNTIME_DIR) return path.join(process.env.XDG_RUNTIME_DIR, "avd/running");
  return path.join(os.tmpdir(), `android-${os.userInfo().username}`, "avd/running");
}

/** `key=value` lines, as the emulator writes its .ini files. */
export function iniValues(text: string): Map<string, string> {
  return new Map(text.split(/\r?\n/).flatMap(line => {
    const index = line.indexOf("=");
    return index > 0 ? [[line.slice(0, index).trim(), line.slice(index + 1).trim()] as const] : [];
  }));
}

export async function advertisements(): Promise<Advertisement[]> {
  const directory = discoveryDirectory();
  const files = await readdir(directory).catch((error: NodeJS.ErrnoException) => {
    if (error.code === "ENOENT") return [] as string[];
    throw error;
  });
  const found: Advertisement[] = [];
  for (const file of files) {
    const pid = Number(/^pid_(\d+)\.ini$/.exec(file)?.[1]);
    if (!pid) continue;
    try { process.kill(pid, 0); } catch { continue; } // Crashed emulators leave stale advertisements.
    const text = await readFile(path.join(directory, file), "utf8").catch(() => "");
    const values = iniValues(text);
    const consolePort = values.get("port.serial");
    if (!consolePort || !/^\d+$/.test(consolePort)) continue;
    const port = Number(values.get("grpc.port"));
    found.push({
      serial: `emulator-${consolePort}`, name: values.get("avd.name"), directory: values.get("avd.dir") || undefined, pid,
      port: Number.isInteger(port) && port >= 1 && port <= 65535 ? port : undefined,
      token: values.get("grpc.token") || undefined,
    });
  }
  return found;
}

/** Selects exactly one running emulator by serial and/or AVD name; both must agree when given. */
export async function emulatorEndpoint(serial?: string, name?: string): Promise<Endpoint> {
  const matches = (await advertisements()).filter(item => (!serial || item.serial === serial) && (!name || item.name === name));
  const wanted = serial ?? name;
  if (!matches.length) throw new Error(`No running emulator matches ${wanted}${serial && name ? ` (${name})` : ""}. Start the AVD first.`);
  if (matches.length > 1) throw new Error(`Multiple emulators run ${name}. Select one with --serial: ${matches.map(item => item.serial).join(", ")}`);
  const selected = matches[0]!;
  if (!selected.port) throw new Error(`${selected.serial} does not advertise a gRPC endpoint. Update the Android Emulator, then restart the device from Tern.`);
  if (!selected.token) throw new Error(`${selected.serial} was started without token gRPC access (for example by Android Studio). Stop it, then start it from Tern to embed it.`);
  return { ...selected, port: selected.port, token: selected.token };
}

const SERVICE = "/android.emulation.control.EmulatorController/";

/** Frame kinds of `elide-tern-broker grpc` (crates/broker/src/grpc.rs). */
const OPEN = 1, MESSAGE = 2, END = 3, CANCEL = 4, DONE = 5;

type Call = { message: (message: Buffer) => void; done: (error?: Error) => void };

/** The end of a call: an i32 gRPC status, negative when the transport failed, and its text. */
function status(payload: Buffer): Error | undefined {
  const code = payload.readInt32LE(0);
  if (!code) return undefined;
  let text = payload.toString("utf8", 4);
  try { text = decodeURIComponent(text); } catch { /* not percent-encoded */ }
  const label = code < 0 ? "Emulator gRPC failed" : `Emulator gRPC error ${code}`;
  return Object.assign(new Error(`${label}${text ? `: ${text}` : ""}`), { code });
}

/**
 * gRPC over plaintext loopback HTTP/2, authenticated with the emulator console token. The broker
 * beside this script carries the calls: Elide's `node:http2` has no client.
 */
export class EmulatorClient {
  private readonly child: ChildProcessWithoutNullStreams;
  private readonly calls = new Map<number, Call>();
  private last = 0;
  private closed = false;
  private ended = false;

  constructor(endpoint: Endpoint, onClose: (error?: Error) => void) {
    const broker = path.join(path.dirname(process.argv[1]!), "elide-tern-broker");
    const child = this.child = spawn(broker, ["grpc", String(endpoint.port)], { stdio: ["pipe", "pipe", "pipe"] });
    let detail = "";
    const end = (reason?: string) => {
      if (this.ended) return;
      this.ended = true;
      const error = new Error(reason || "The emulator closed the connection.");
      const calls = [...this.calls.values()];
      this.calls.clear();
      if (this.closed) return;
      for (const call of calls) call.done(error);
      onClose(error);
    };
    child.once("error", error => end(`Cannot run ${broker}: ${errorMessage(error)}`));
    child.once("close", () => end(detail.trim().replace(/^elide-tern: /, "")));
    child.stdin?.on("error", () => {}); // The close reports why the broker went.
    child.stderr.setEncoding("utf8");
    child.stderr.on("data", (text: string) => { detail = (detail + text).slice(-4096); });
    let length: number | undefined;
    readRecords(child.stdout, () => length ?? 4, record => {
      if (length === undefined) { length = record.readUInt32LE(0); return; }
      length = undefined;
      const kind = record[0], id = record.readUInt32LE(1), payload = record.subarray(5), call = this.calls.get(id);
      if (!call) return;
      if (kind === MESSAGE) call.message(payload);
      else if (kind === DONE) { this.calls.delete(id); call.done(status(payload)); }
    }).catch(error => { child.kill(); end(errorMessage(error)); });
    const token = Buffer.from(endpoint.token);
    const head = Buffer.alloc(4);
    head.writeUInt32LE(token.length);
    child.stdin?.write(Buffer.concat([head, token]));
  }

  /** The broker ends with its input. */
  close(): void {
    this.closed = true;
    this.child.stdin?.end();
  }

  private send(kind: number, id: number, payload: Uint8Array = Buffer.alloc(0)): void {
    if (this.ended || this.closed) return;
    const head = Buffer.alloc(9);
    head.writeUInt32LE(payload.length + 5, 0);
    head[4] = kind;
    head.writeUInt32LE(id, 5);
    this.child.stdin?.write(Buffer.concat([head, payload]));
  }

  private request(method: string, call: Call): number {
    const id = ++this.last;
    this.calls.set(id, call);
    this.send(OPEN, id, Buffer.from(SERVICE + method));
    return id;
  }

  unary(method: string, message: Proto = new Proto()): Promise<Fields> {
    const { promise, resolve, reject } = Promise.withResolvers<Fields>();
    let reply: Buffer | undefined;
    const id = this.request(method, {
      message: message => { reply = message; },
      done: error => error ? reject(error) : resolve(decode(reply ?? Buffer.alloc(0))),
    });
    this.send(MESSAGE, id, message.finish());
    this.send(END, id);
    return promise;
  }

  /** Server stream; the returned function cancels it. */
  subscribe(method: string, message: Proto, onMessage: (fields: Fields) => void, done: (error?: Error) => void): () => void {
    const id = this.request(method, { message: message => onMessage(decode(message)), done });
    this.send(MESSAGE, id, message.finish());
    this.send(END, id);
    return () => { if (this.calls.delete(id)) this.send(CANCEL, id); };
  }

  /** Client stream kept open for ordered input delivery. */
  publish(method: string, done: (error?: Error) => void): { send(message: Proto): void; end(): void } {
    const id = this.request(method, { message: () => {}, done });
    return {
      send: message => { if (this.calls.has(id)) this.send(MESSAGE, id, message.finish()); },
      end: () => this.send(END, id),
    };
  }
}
