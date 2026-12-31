import { existsSync } from "node:fs";
import path from "node:path";
import { runDisplay, type FrameStyle, type ToolbarButton } from "../android/display";
import { errorMessage } from "../android/process";
import { devices } from "./devicectl";
import { boot, create, find, list, mask, preflight, reclaim, remove, runtimes, shadowed, shutdown, XcodeError } from "./simctl";
import { SimulatorDevice } from "./simulator";

const NAVIGATION: readonly ToolbarButton[] = ["home", "recents"];
const USAGE = `Usage: elide-tern-ios COMMAND [OPTIONS]

Commands:
  list       List iOS simulators, and the iPhones and iPads paired with this Mac
  runtimes   List installed iOS runtimes with their iPhone and iPad device types
  create     Create a simulator (--name, --type, --runtime)
  start      Boot a simulator headless and wait until it has booted
  stop       Shut a simulator down
  delete     Delete a stopped simulator and its data (requires --yes)
  display    Show and control a running simulator in this terminal until closed
             (with --start, boot it first, showing progress)

Options:
  --json              Print one JSON result object (errors also on stderr)
  --udid UDID         The simulator
  --name NAME         create: the new simulator's name; display: the name in the pane's title
  --type TYPE_ID      create: device type identifier (list them with runtimes)
  --runtime ID        create: runtime identifier (list them with runtimes)
  --start             display: boot the simulator unless it runs, showing progress
  --frame STYLE       display: device (generic frame, default), rounded (no frame, rounded corners) or raw
  --yes               Confirm deletion
  --help              Show this help

Requires macOS with Xcode and an installed iOS simulator runtime. Display needs a
terminal with kitty graphics (a Tern pane, kitty, Ghostty, WezTerm) and the
elide-tern-ios-screen helper beside this executable (ELIDE_TERN_IOS_SCREEN overrides it).
Nothing here opens Simulator.app or Device Hub. Paired iPhones and iPads are listed
only: Elide runs iOS apps on simulators.
`;
const UDID = /^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$/;
const IDENTIFIER = /^com\.apple\.CoreSimulator\.[A-Za-z0-9.-]+$/;

type Command = "list" | "runtimes" | "create" | "start" | "stop" | "delete" | "display";
type Args = { command: Command; json: boolean; yes: boolean; start: boolean; udid?: string; name?: string; type?: string; runtime?: string; frame?: string };

function parseArgs(argv: string[]): Args {
  const commands: Record<string, true> = { list: true, runtimes: true, create: true, start: true, stop: true, delete: true, display: true };
  const command = argv[0];
  if (!command || !Object.hasOwn(commands, command)) throw new Error(`Expected a command.\n${USAGE}`);
  const args: Args = { command: command as Command, json: false, yes: false, start: false };
  const seen = new Set<string>();
  const strings: Record<string, true> = { udid: true, name: true, type: true, runtime: true, frame: true };
  for (let i = 1; i < argv.length; i++) {
    const flag = argv[i]!;
    const key = flag.slice(2);
    if (!flag.startsWith("--") || seen.has(key)) throw new Error(`Invalid or repeated argument ${flag}. Use --help.`);
    seen.add(key);
    if (key === "json" || key === "yes" || key === "start") args[key] = true;
    else if (Object.hasOwn(strings, key)) {
      const value = argv[++i];
      if (!value || value.startsWith("--")) throw new Error(`Missing value for ${flag}.`);
      Object.assign(args, { [key]: value });
    } else throw new Error(`Unknown option ${flag}. Use --help.`);
  }
  const only = (key: string, allowed: string[]) => {
    if (seen.has(key) && !allowed.includes(command)) throw new Error(`--${key} is only valid for ${allowed.join(" or ")}.`);
  };
  only("udid", ["start", "stop", "delete", "display"]);
  only("name", ["create", "display"]);
  only("type", ["create"]);
  only("runtime", ["create"]);
  only("yes", ["delete"]);
  only("start", ["display"]);
  only("frame", ["display"]);
  only("json", ["list", "runtimes", "create", "start", "stop", "delete"]);
  if (args.frame !== undefined && !["device", "rounded", "raw"].includes(args.frame)) throw new Error("--frame must be device, rounded or raw.");
  if (["start", "stop", "delete", "display"].includes(command)) {
    if (!args.udid) throw new Error(`${command} requires --udid.`);
    if (!UDID.test(args.udid)) throw new Error(`Invalid simulator UDID ${args.udid}.`);
  }
  if (command === "create" && (!args.name || !args.type || !args.runtime)) throw new Error("create requires --name, --type and --runtime.");
  if (args.name !== undefined && (args.name.length > 64 || /[\x00-\x1f\x7f]/.test(args.name) || args.name.startsWith("-"))) {
    throw new Error("Invalid simulator name. Use 1–64 characters without control characters, not beginning with a hyphen.");
  }
  for (const key of ["type", "runtime"] as const) {
    if (args[key] !== undefined && !IDENTIFIER.test(args[key])) throw new Error(`Invalid --${key} identifier ${args[key]}.`);
  }
  if (command === "delete" && !args.yes) throw new Error("Deletion requires --yes. This permanently deletes the simulator and its data.");
  return args;
}

/** The SimulatorKit helper: beside this executable unless ELIDE_TERN_IOS_SCREEN names one. */
function screenHelper(): string {
  const helper = process.env.ELIDE_TERN_IOS_SCREEN || path.join(path.dirname(process.argv[1]!), "elide-tern-ios-screen");
  if (!existsSync(helper)) throw new Error(`The iOS screen helper is missing: ${helper}. Run make ios.`);
  return helper;
}

async function display(args: Args): Promise<void> {
  const udid = args.udid!;
  const style = (args.frame ?? "device") as FrameStyle;
  const title = SimulatorDevice.title(args.name ?? udid.slice(0, 8), udid);
  await runDisplay(title, async (progress, signal) => {
    await preflight();
    let simulator = await find(udid);
    const name = simulator.name;
    let notice: string | undefined;
    if (simulator.state !== "Booted") {
      if (!args.start) throw new Error(`${name} is not running. Start it from the device manager.`);
      progress(`Starting ${name}…`);
      try {
        await boot(udid, signal);
        if (signal.aborted) throw new Error(`Starting ${name} was cancelled.`);
      } catch (error) {
        if (signal.aborted) await shutdown(udid).catch(() => {});
        throw error;
      }
      if (await shadowed(udid)) {
        progress("Taking over input from Device Hub…");
        await reclaim(udid);
      }
      simulator = await find(udid);
    } else if (await shadowed(udid)) {
      notice = "Device Hub holds this simulator's input, so buttons and keys may not respond. Stop it and start it here to take over.";
    }
    progress(`Connecting to ${name}…`);
    return new SimulatorDevice({ ...simulator, name: args.name ?? simulator.name }, screenHelper(), await mask(simulator.typeIdentifier), notice);
  }, style, NAVIGATION);
}

async function main(args: Args): Promise<void> {
  if (args.command === "display") return display(args);
  await preflight();
  let result: Record<string, unknown> = {};
  switch (args.command) {
    case "list": {
      // A failing devicectl (Xcode before 15) leaves the simulators listed.
      const [{ simulators, warnings }, paired] = await Promise.all([
        list(), devices().then(found => ({ found }), (error: unknown) => ({ found: [], problem: errorMessage(error) })),
      ]);
      if ("problem" in paired) warnings.push(`Paired iPhones and iPads are not listed: ${paired.problem}`);
      result = { simulators, devices: paired.found, ...warnings.length ? { warnings } : {} };
      break;
    }
    case "runtimes": result = { runtimes: await runtimes() }; break;
    case "create": {
      const udid = await create(args.name!, args.type!, args.runtime!);
      result = { message: `Created ${args.name}.`, udid, name: args.name };
      break;
    }
    case "start": {
      await boot(args.udid!);
      const { name, udid } = await find(args.udid!);
      result = { message: `${name} is running.`, udid, name };
      break;
    }
    case "stop": {
      const { name, udid } = await find(args.udid!);
      await shutdown(udid);
      result = { message: `Stopped ${name}.`, udid, name };
      break;
    }
    case "delete": {
      const { name, udid } = await find(args.udid!);
      await remove(udid);
      result = { message: `Deleted ${name}.`, udid, name };
      break;
    }
  }
  if (args.json) console.log(JSON.stringify(result));
  else if (typeof result.message === "string") console.log(result.message);
  else console.log(JSON.stringify(result, null, 2));
}

const argv = process.argv.slice(2);
try {
  if (argv.length === 1 && (argv[0] === "--help" || argv[0] === "-h")) process.stdout.write(USAGE);
  else await main(parseArgs(argv));
} catch (error) {
  const message = errorMessage(error);
  console.error(message);
  if (argv.includes("--json")) console.log(JSON.stringify({ error: message, ...error instanceof XcodeError ? { code: error.code } : {} }));
  process.exitCode = 1;
}
// Elide keeps waiting for a paused stdin; the display has restored the terminal by now.
process.exit(process.exitCode ?? 0);
