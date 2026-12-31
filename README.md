# Elide for Tern

A Luau plugin backed by a native broker and disposable embedded Elide workers.
Notebook workers load the same C ABI and Cap'n Proto SDK used by Elide Studio.
Test and server hosts supervise the canonical runtime independently; GraalVM is
never loaded into Tern's UI process.

Native surfaces cover REPL, Tests, Debug, Compose previews, Android devices, serving and trace inspection. Project
sessions share runs and debugger state between views and the built-in agent. SDK LSP/MCP channels
have broker plumbing; standard client transports and live WebSocket MCP attachment
remain follow-up work.

## Install

On macOS with Apple Silicon, with Tern 0.9.58 or newer and an `elide` on `PATH` whose
`elide tern --help` lists `repl`, `project` and `debug`:

```sh
curl -fsSL https://raw.githubusercontent.com/elide-dev/tern/main/scripts/install.sh | sh
```

For the build of the current `main`, name the nightly release:

```sh
curl -fsSL https://raw.githubusercontent.com/elide-dev/tern/main/scripts/install.sh | sh -s nightly
```

[`scripts/install.sh`](scripts/install.sh) downloads the release's `elide-tern-macos-arm64.tar.gz`,
checks it against `SHA256SUMS` and hands the unpacked package to `tern plugin install --force`; run
it again to update. The package holds the plugin and its helpers (broker, worker, Android and iOS),
not a runtime. To install by hand, unpack the archive from the
[releases](https://github.com/elide-dev/tern/releases) and run `tern plugin install ./elide`. A
linked checkout, or the retired `0.1.0-preview.1` bundle, has to be unlinked first
(`tern plugin unlink elide`); `tern plugin remove elide` uninstalls.

Settings are optional and live in `config.json` in the plugin's data folder
(`~/Library/Application Support/Tern/plugin-data/elide/`), which updates keep. What this
document calls `plugin/config.json` is that file for an installed plugin; relative paths in it
resolve from the plugin directory, so use absolute ones. **Open REPL** is the one feature that
needs a setting: `sdk`, the directory of an unpacked Elide embedded SDK for your Elide version.

```sh
mkdir -p ~/.local/share/elide-embed
curl -fsSL https://dl.elide.dev/artifacts/release/1.6.4/elide.embed.python.macos-arm64.tgz \
  | tar -xz -C ~/.local/share/elide-embed
```

```json
{ "sdk": "/Users/you/.local/share/elide-embed" }
```

Every push to `main` replaces the `nightly` release; versioned releases are cut by merging the
release-please pull request that the **Release** workflow opens when run by hand.

## Development

Requires Rust via rustup (this checkout pins the nightly required by `../elide`), Cap'n Proto
(capnp compiler), Python 3, Tern 0.9.58 or newer, Bun, StyLua 2.5.2 and Lua 5.4 (`mise install` provides both).
Native SDK execution
supports macOS arm64 and Linux amd64, subject to the selected SDK's deployment requirements.
The configured runtime must support `elide tern`; `make link` builds the helpers and links the plugin. The broker links
the runtime crates `elide-embed-host` and `elide-project-session` from a sibling `../elide`
checkout of `elide-dev/runtime`, so building needs access to that repository. `.elide-revision`
names the oldest runtime revision the plugin builds against; `make check` verifies that `../elide`
contains it.

Compose previews are hosted by the runtime (`elide tern compose`). To try an unreleased
runtime, `make previewing` builds its development host from `../elide` into
`dist/elide-tern-compose`; set `compose` in `plugin/config.json` to that path.
`make android` and `make ios` bundle JavaScript into `dist/elide-tern-android` and
`dist/elide-tern-ios`. Bun is a build and test tool only. Tern runs the bundles with the
configured `runtime`, without loading project dotenv or properties files. Setting `android`
or `ios` overrides the whole command with a custom executable.
`make test-android-unit` runs its unit tests.

```sh
make build
make test-unit   # Lua, Bun and Rust unit tests, broker and release-installer checks (also `make test`)
make check
cp plugin/config.example.json plugin/config.json
# Set sdk to a complete extracted embedded SDK directory.
make smoke SDK=/path/to/elide-embed
make test-surface SDK=/path/to/elide-embed RUNTIME=/path/to/elide
make link
```

`make link` installs the local plugin into Tern. Open **Elide → Open REPL**
from its command palette. The native REPL has a language picker with Tern's Material
language icons; Ctrl+L also opens it, arrows choose and Enter switches. Each language
retains its draft, undo state and history. The entire REPL shares one notebook kernel. Enter evaluates and Shift+Enter
inserts a newline. `/help` lists the shared REPL commands. Clear clears the transcript;
it does not reset the runtime. Before launching, the plugin checks that `sdk` names an
embedded SDK directory (it holds `embedder.json`) and that `broker` exists, and names the
bad path in a toast otherwise. A REPL that fails to start keeps its pane open with the
error until you press Enter, instead of closing behind Tern's exit dialog.

### Project workspace

Open Tern in a directory containing `elide.pkl` (or any child directory), then click
**Workspace** in the status bar or choose **Open project workspace** in the palette.
This creates a project tab with Tern's Files browser, native file editor, a terminal,
and a compact icon toolbar for Build, Test, Run, Debug, REPL, and static serving.
The play button runs the project's tests on the full Tests page; `elide test` typed in a
terminal draws inline instead.
Buttons have hover labels and accessible names. The toolbar sits above the editor; its height
is capped, so closing the editor gives the toolbar's rows back to the terminal, and the
toolbar closes once nothing else is left in its tab. All panes use Tern's normal
adjustable splits. Opening the workspace again refreshes its toolbar without resetting
your layout. Project actions retain their original root as focus changes.

The editor starts with `elide.pkl`; ordinary Files clicks reuse that editor within
the active project workspace. Explicit split/tab opens retain Tern's placement,
and modified selection gestures stay native. Unsaved documents remain available
when another file opens over them. The bottom terminal launches in the project
root; reopening a workspace preserves an existing shell's current directory.
Editing, undo, saving, and dirty buffers belong to Tern's native editor. Test/REPL/server
results open beside the editor; clicking their action again focuses the existing pane.
Build, Run and Install open the runtime's full pages where it has them (its `<command> --help` lists `--surface`);
on an older runtime their plain output stays in the pane until Enter.
This does not yet register Elide LSP providers, debugger decorations, or coverage gutters.

`make test-workspace` verifies native file routing, unsaved edits, project isolation
and the terminal's actual working directory in an isolated desktop window.

The SDK executes JavaScript and Python with shared live bindings: define
`const y = {hi: 5}` in JavaScript, switch to Python and evaluate `y.hi`.
Statements stay silent and object results render as expandable native JSON trees.
Language labels appear only when the cell language changes. CEL evaluates shared
data snapshots; Pkl evaluates modules and publishes its JSON result as `_`.
Kotlin supports module declarations, not bare expressions or automatic `main`
execution. TypeScript and Wasm still need execution adapters.

`make repl` builds the shared frontend from the sibling `../elide` checkout through
its Makefile. To use another runtime checkout, link it at `../elide`: the broker builds
against that directory (its path dependencies in `crates/broker/Cargo.toml`), so `make` refuses
an `ELIDE_SOURCE` that is elsewhere. `make test-surface` opens
an isolated headless Tern renderer and tests real kernels, icons, pointer/keyboard
switching, preserved drafts/bindings and teardown. Captures go in `.dev/scratch/`.
The launcher currently supports local hosts; remote hosts require their own native
launcher and SDK installation.

`plugin/config.json` is ignored. The default broker is `../dist/elide-tern-broker`;
keep `elide-tern-worker` beside it. Every native surface launches as
`<runtime> test|serve|build|run|install|help …` or `<runtime> tern <repl|project|debug|compose>`, so a runtime built
from a branch with those commands needs no separate launchers. The plugin probes each runtime path once with
`--help-all` before its first `tern` launch and reports a runtime that lacks the command
instead of letting an older runtime resolve `tern` as a project script; `test`, `build`, `run` and `install` read
their own `--help` for `--surface`. The optional `repl`, `serve`, `test`,
`project` and `debug` settings name an explicit launcher executable for one surface,
which the `dist/elide-tern-*` development shims provide (`make testing`, `make project`, `make debugging` and so on;
`make link` builds only the broker, worker and Android helper). An optional `state` setting selects a short,
private broker directory if Tern's plugin-data path exceeds Unix socket limits.
Never store SDK binaries or machine-specific configuration in source control.
The native SDK is user-supplied; no archive is downloaded automatically.

`make types` exports the installed Tern's Luau definitions. Formatting checks
parse Luau; a successful build does not establish visual acceptance in Tern.

See [architecture](docs/architecture.md), [broker protocol](docs/protocol.md),
and [upstream provenance](third_party/README.md).

### Compose previews

Open a saved Kotlin `.kt` file and choose **Open Compose preview**, or click **Preview**
in the project workspace toolbar. The preview is one pane: a live page that shows the renderer's
startup, then the file's `@Preview`, multipreview, member-function and `@PreviewParameter`
cards; Tern's browser toolbar stays hidden. Every card runs its composition: click to focus a
card, drag or scroll to interact, and type when the card reports keyboard support. Escape
releases input. Wheel input is translated to touch drags for the Android layoutlib host. The
page's toolbar holds icon buttons, named in their tooltips: **Refresh previews**, **Stop
renderer**, **Open source** and **Close preview**.

Opening a preview resolves the enclosing Elide workspace and selects the nearest Android APK
consuming that source set. `elide build` confirms the application's inputs first, then Komodo
compiles and renders the cards. Kotlin edits in native and Elide source editors, including
unsaved buffers, reach the running composition without a build; saved dependency sources are
watched too and refresh through an incremental build. Resource and project-configuration saves
rebuild the required inputs automatically. Editing a source the live compiler cannot apply
(Java, build-only processing) asks you to save it, as in VS Code.
Preview code executes locally with your permissions: open only projects you trust.

One preview runs per workspace: previewing another file of the workspace shows it in the
running preview's pane. The workspace's preview service (the Komodo language server, the
compiler and the hosted cards) stays warm for 10 minutes after its pane closes, so the next
preview paints at once; it starts nothing before the first preview. **Stop renderer** stops it
at once; the pane stays, and its first button becomes **Start previews**. Closing the pane ends
its session at once. A plugin reload takes over the open preview panes (the service stays warm)
and never automatically executes previews.

Requires an Android-capable Elide runtime that provides `elide tern compose`, the project's
Android SDK/dependencies, a JDK 17+ and a Komodo editor bundle with its Compose compiler plugins
set as `compose_komodo`. On macOS, build the bundle from Komodo source with
`bazel build --config=local //src/dev/elide/kotlin/editor/analysis/image:bundle`. An unavailable
or incompatible Komodo is an error in the page. On first render, the runtime downloads the
pinned, SHA-256-verified layoutlib runtime from Google Maven. Supported plugin hosts are
macOS arm64/x64 and Linux x64.
Optional `plugin/config.json` settings:

- `compose`: an executable implementing `open`/`serve` (such as the development host from
  `make previewing`); unset uses `<runtime> tern compose`.
- `compose_java`: JDK's `java` executable; otherwise uses the resolved project JDK.
- `compose_cache`: renderer cache directory; defaults to the plugin's data directory.
- `compose_komodo`: the `komodo` executable of a Komodo editor bundle (required).
- `compose_keep_alive_minutes`: how long the preview service stays warm after its pane closes;
  defaults to 10, and `0` stops it with its pane.

Compile errors keep the last frames with an error status; the next edit can recover.
Rendering failures appear on individual cards, which keep their last good pixels.
It uses Komodo's protocol-2 `workspace-fir` preview session. Animation fidelity follows the
installed Komodo/layoutlib host; the tested Komodo build can stall infinite transitions at a
cycle boundary even while coroutine timers advance. Source refreshes reuse the session but may
reset composition state. IME composition and clipboard paste are not supported by the live
keyboard protocol.
Run `make test-compose RUNTIME=/path/to/elide COMPOSE_PROJECT=/path/to/compose-project
COMPOSE_FILE=relative/path/Previews.kt` for the preview service as the plugin drives it, on a copy
of the project under `/tmp`: canonical paths, previews going live, a rejected editor post
suspending the preview, a project whose first load fails, and closing a session.

Only one page controls a session. Its loopback URL contains a temporary access token; do not
share it. The page follows Tern's light or dark theme setting, or the system's appearance.

Layout inspection, arbitrary-composable agent rendering and MCP are not provided. Galleries
allow 32 cards, 8 MiB per PNG, 32 MiB in total and 4096 pixels per side.
No embedded SDK is required for Compose itself.

### Android devices

Choose **Show device manager** from the palette, even outside an Elide project. The
native manager lists virtual devices (AVDs) with their running emulator serials, then
attached physical devices; an icon marks each row as virtual or physical. Icon buttons
create and refresh in the header, and start, show, stop and delete on each row, shown only
when applicable; their tooltips name them. Palette commands create, start, stop and delete
virtual devices, and **Show Android device** picks any running emulator or connected
device; they work without a project too. **Refresh** reads changes made by Android Studio
or other terminals; its tooltip names the SDK. A line under the list counts virtual devices
and connected physical devices. Deletion asks for confirmation and refuses running or locked
devices; creation never overwrites an existing device.

The **Elide devices** widget (palette › Edit widgets…, `elide/devices`) names in the widget bar
the device the next Elide run uses, on the platform (Android or iOS) of the last run Elide
announced: the one attached device or booted simulator, the last run's when several are, else the
project's own, which Elide starts. Its card lists both platforms, the shown one first, with the
manager's icon buttons: create on each platform, show and stop on running devices, start on
stopped ones, then refresh and the device manager (for Wi-Fi pairing, delete and the frame
style). Its lists refresh every 15 s while it is in the bar, and at once after a run or a change
made from Tern.

The project menu and workspace toolbar offer **Show device manager** for the project.
This evaluates the project's Android configuration using the configured Elide runtime;
workspaces with multiple Android members show a member picker. A header button creates the
project's configured device with Elide's `android-avd` target and configured settings.
Custom creation selects an installed system image, hardware profile and name. Non-Android
projects report a configuration error; use the standalone manager instead.

The Wi-Fi button in the manager's header pairs a phone over Wi-Fi, as Android Studio's
**Pair devices over Wi-Fi** does (Android 11 or later, on the same network as this computer;
on the phone: Developer options › Wireless debugging). The view shows a QR code for **Pair
device with QR code**; once the phone scanned it, the manager pairs and returns to the list
as soon as the phone connects. Phones showing **Pair device with pairing code** are listed
below it; their key button asks for the six digits. Paired phones connect through adb's mDNS
discovery and join the list as physical devices, where **Show** mirrors them. Pairing needs
Platform-Tools with mDNS (`adb mdns check`); **Back** returns to the list.

On macOS, adb finds devices with multicast, which Local Network privacy allows only for
apps granted it (Terminal by default). The adb server, shared by every tool, has the
permission of the app that started it, so pairing from Tern or Android Studio works only when
that app is on under System Settings › Privacy & Security › Local Network. When Bonjour sees
a device waiting to pair that adb does not, the view says so; turn the app on and run
`adb kill-server`.

Requires a local Android SDK with Emulator, Platform-Tools, Command-line Tools and a
JDK for `avdmanager`. Install system images with Android Studio or `sdkmanager` first:
the helper does not install packages or accept licenses. SDK resolution follows Elide:
explicit `android_sdk` override, project `android.sdk`, environment, conventional SDK
locations. An explicit missing path fails rather than silently selecting another SDK.
Optional `plugin/config.json` settings:

- `android`: helper executable; defaults to `../dist/elide-tern-android`.
- `android_sdk`: SDK directory override, distinct from the embedded Elide `sdk` setting.

**Start** opens the device pane at once and starts the emulator there, without an OS
window: the pane shows the device's name, an animated bar and the current step (starting,
connecting, waiting for the screen) with the elapsed time, then the screen. A failed start
stays on screen with its error until the pane is closed; closing the pane before the
emulator registers stops it again. **Show** opens a running device. The device pane takes
the place of an open Compose preview, else of the manager; the manager closes either way.
Showing a device that already has a pane moves that pane there. The pane draws the screen
with the kitty graphics protocol from the emulator's gRPC screenshot stream and updates
whenever the screen changes. Clicks and drags are touches, Alt+drag is a two-finger pinch or
rotate, and the wheel scrolls. Keys and pasted text go to the device. A rounded, outlined,
translucent bar below the screen, only as wide as its buttons, holds quiet icon buttons in
Tern's style, highlighted on hover and press: Back, Home and Recent apps in the pane's center,
Power and the volume keys to their left, the rotation buttons and Close to their right, each
group set off by a separator. Notices show left of the bar. Narrow panes drop the rotation
buttons first, then Power and the volume keys.

The screen sits in its device's frame. Emulators use the art in the SDK's `skins/`
directory for their hardware profile; otherwise the pane looks the profile id, or a phone's
codename or model, up in an index of AOSP's Pixel and Nexus art bundled with the plugin, picks
the posture of the display's shape, downloads its files from `android.googlesource.com` and
caches them. Devices without art get a generic
dark frame of the screen's shape, with the corners the device reports (square when it
reports none) and its camera cutout drawn where the device says it is, so the frame never
hides status bar items. For an emulator, Device frame and
Rounded corners turn on the system image's emulation overlay for its hardware profile (as
the emulator does when it shows that skin in its own window), so the device lays out around
the frame's rounded corners and camera cutout. When the image has no overlay for the
profile, Device frame measures the camera in the skin's display mask and, where the device
reports no cutout there, adds one with a fabricated overlay (`tern_<profile>_cutout…`, kept
on the device; rooted images only), which moves the status bar clear of the camera and the
frame's top corners. A corner radius cannot be added that way; the pane says so when the
device does not report its frame's shape. The frame turns with the screen. **Set device
frame style** in the palette, or the phone button in the manager's header, picks **Device
frame**, **Rounded corners** (no frame, the screen inset with rounded corners; nothing is
sent over the network) or **Screen only** (the bare rectangle). The choice is shared by
every window and applies to device panes opened afterwards.

Typing and the hardware buttons need the AVD's keyboard input (`hw.keyboard = yes` in its
`config.ini`). **Create** enables it, as Android Studio does; for other AVDs the pane names
the setting when it drops a key. Touches land on the center of the terminal cell under the
pointer, because Tern rounds the cell size it reports.

**Show** on a physical device (connected over USB or Wi-Fi, with USB debugging allowed)
mirrors it in the same kind of pane, over adb alone: nothing is installed on the device.
Frames come from `screenrecord`, sized to the pane and sent only when the screen changes;
the pane follows the device's rotation. With `ffmpeg` on PATH they're H.264 from the device's
encoder, decoded on the host. Without it, screenrecord reads back raw frames, which slows the
device while its screen moves, so they're smaller and look softer, and the pane suggests
installing ffmpeg. Each touch is sent when the button is released: a
click is a tap, a held click a long press, a drag one swipe from its start to its end, so the
device shows the drag only afterwards. Alt+drag sends one finger. Typing covers ASCII text
and named keys; modifier shortcuts and the wheel need Android 13 or later (older releases
scroll with a short swipe). The rotation buttons lock the orientation, turning auto-rotate
off on the device. Unauthorized or offline devices are listed without **Show**.

When an emulator's pane closes, through its Close button or Tern's, Tern asks whether to
stop the emulator too, unless it already stopped; **Keep the emulator running** or Escape leaves it
running. The answer you gave last is listed first. **Stop** terminates only the selected
emulator; its pane then closes, as does a mirror whose device disconnects.
Emulators started elsewhere (for example by Android Studio) expose no token-authenticated
gRPC endpoint and cannot be shown: stop them, then start them from Tern. Audio plays on the
host. On macOS, start uses host GPU rendering (`-gpu host`).

Run either helper directly with `elide` on `PATH`. No Tern, Bun, Node or sibling checkout is needed:

```sh
dist/elide-tern-android list
dist/elide-tern-android images
dist/elide-tern-android profiles
dist/elide-tern-android create --name demo \
  --image 'system-images;android-36;default;arm64-v8a' --device pixel_6
dist/elide-tern-android start --name demo              # no OS window
dist/elide-tern-android wait --name demo               # until it finished booting
dist/elide-tern-android display --name demo            # in a kitty-graphics terminal
dist/elide-tern-android display --name demo --start    # start it there, showing progress
dist/elide-tern-android display --serial R5CT1234ABC   # mirror a physical device
dist/elide-tern-android stop --name demo               # or --serial emulator-5554
dist/elide-tern-android delete --name demo --yes
dist/elide-tern-android pairing                       # QR code and pairing-code devices, as JSON lines
dist/elide-tern-android pair --address 192.168.1.23:37115 --code 123456
dist/elide-tern-android create --root /path/to/android-project --runtime elide
```

Choose an image/ABI reported by `images` for your machine. `--sdk PATH` overrides SDK
discovery; `--json` emits structured results/errors. For ambiguous workspaces, CLI callers
pass the Android member directory as `--root`. A conflicting manifest `android.sdk`
cannot be overridden for Elide's configured creation target: correct it or create a
custom AVD. Helpers support macOS/Linux SDK tools; Windows `.bat` launchers are not supported.

With an installed, host-compatible image, run
`make test-android ANDROID_IMAGE='system-images;android-34;default;arm64-v8a'`
(optionally `ANDROID_SDK=/path/to/sdk`). This creates an isolated AVD, checks its keyboard
setting, overwrite and deletion protection, starts/stops/restarts it, draws one display frame
over a pseudo-terminal, then deletes it. It also covers the persistent advisory lock
Android leaves behind after a clean emulator exit.

`make test-android-pair` checks Wi-Fi pairing with a fake adb in a real Tern window: the
drawn QR code is decoded from the window's screenshot (macOS CoreImage, through `swift`),
then both pairing modes run end to end.

### iOS simulators

On macOS with Xcode, the device manager lists iOS simulators in its own **iOS devices** section
below the Android devices, also when no Android SDK is configured. Rows show each simulator's state,
runtime and device type; **Start** and **Delete…** apply to stopped simulators, **Show** and
**Stop** to running ones, and the header's plus button creates one from an installed runtime and
device type. Palette commands **Create**, **Start**, **Show**, **Stop** and **Delete iOS
simulator** do the same without the manager. Simulators boot headless: Simulator.app and
Xcode's Device Hub are never opened. An Apple mark tells simulators from physical devices.

iPhones and iPads paired with this Mac (Xcode 15 or later, `xcrun devicectl`) follow the
simulators with their connection state, iOS version and model. They are listed only: Elide runs
iOS apps on simulators, and no public interface streams or drives a device's screen.

**Start** opens the simulator's pane titled `NAME · <first 8 UDID digits>` with progress, then
its screen in the device type's own frame, drawn from the DeviceKit chrome of your Xcode
(bezel and, on older phones, the Home button; rendered once per device type and cached), or the
generic frame with the device's real corner radius when Xcode has none; the sensor housing
(Dynamic Island or notch) is painted black when Xcode's mask for the device type is usable.
Clicks and drags are touches, Alt+drag is a two-finger pinch, and the wheel becomes a paced drag
(iOS has no wheel input). Keys go to the simulator's hardware keyboard; Ctrl stands in for
Command, since a Mac's Cmd shortcuts never reach a terminal pane (Ctrl+A selects all, Ctrl+V
pastes). Characters the keyboard has no key for and pasted text go through the simulator's
pasteboard. The bar holds Home, App Switcher, Lock, the volume keys and both rotations. Closing
the pane asks whether to stop the simulator, with the last answer (for a simulator or an
emulator) listed first.

The screen and input come from `dist/elide-tern-ios-screen`, a Swift helper over Xcode's
private CoreSimulator and SimulatorKit frameworks (adapted from
[baguette](https://github.com/tddworks/baguette), Apache-2.0). Xcode 27's Device Hub can hold a
simulator's input; **Start** takes it back (SpringBoard restarts), and **Show** on such a
simulator says so. Optional `plugin/config.json` setting `ios`: helper executable; defaults to
`../dist/elide-tern-ios`. Requires Xcode with its first launch complete (`sudo xcodebuild
-runFirstLaunch`) and an iOS runtime (`xcodebuild -downloadPlatform iOS`). watchOS, tvOS and
visionOS simulators and devices are not listed.

```sh
make ios
dist/elide-tern-ios list
dist/elide-tern-ios runtimes
dist/elide-tern-ios create --name demo --type com.apple.CoreSimulator.SimDeviceType.iPhone-17 \
  --runtime com.apple.CoreSimulator.SimRuntime.iOS-26-5
dist/elide-tern-ios start --udid UDID                   # headless
dist/elide-tern-ios display --udid UDID --start         # in a kitty-graphics terminal
dist/elide-tern-ios stop --udid UDID
dist/elide-tern-ios delete --udid UDID --yes
```

`make test-ios` creates a temporary simulator on the newest runtime, starts it, draws one
display frame over a pseudo-terminal, checks that Home and a swipe change the screen, then
stops and deletes it.

### Debugging

Choose **Debug** in the project workspace or **Debug project source** in the command
palette. If a supported source file is open in the workspace editor, Debug launches
it; otherwise enter a project-relative path in the panel. The toolbar requires saving
an edited source file before launch; targets execute files on disk. JavaScript/TypeScript
and Python use the runtime's guest debugger. Select **Tests** to debug a JavaScript test file through the test runner.

Add `file:line` breakpoints before launch or while stopped. The panel shows adapter
verification, call stacks, scopes, Continue, Step over/in/out, Pause and Stop. Source
links open the selected frame in Tern's native editor. **Inspect values** and nested
**Inspect** buttons explicitly request value formatting, which may execute guest
getters; inspecting never happens automatically. Old values clear when execution resumes.

While the target is paused, hovering a local variable in Tern's native editor shows its value in
the selected frame, with its type, scope and line. Runtimes whose debugger reads values without
running guest code publish the frame's locals on every pause; with older ones the card appears
after **Inspect values**. Hovering sends no debug request: it runs no getters and takes no
control. A local matches only inside the scope that declares it, when the debugger reports scope
lines. The card shows only while the file on disk is the paused source: an unsaved edit, a
resumed target, another frame, a property access (`obj.total`), a string or a line comment shows
the language server's card instead. It needs a broker built from a runtime that publishes the
frame's locals (`make broker`).

One attachment controls execution; other panels and Carly can observe the same
pause. **Take control** transfers ownership and revokes queued controls from the
previous owner. Closing the controlling view starts a 30-second grace period for
another attachment to take over, then stops the target. Stop ends it immediately.
Debug-test runs cannot overlap ordinary tests writing to the same project output.

Build the development shim with `make debugging` (`make link` does not build shims).
`config.debug` can override the launcher; runtime and project-state settings are shared with Tests.
`make test-debug RUNTIME=/path/to/elide` validates JavaScript and Python in a real
Tern desktop, including value browsing, source navigation, agent/UI handoff, stale
commands, debug tests, busy-program Pause and teardown. Native editor gutter
breakpoints, expression watches, late attachment and JVM debugging remain separate work.

### Servers

Choose **Serve directory or script** in Tern's command palette, or type `elide serve`
in any Tern terminal. Both use the canonical Rust serving surface, independently of REPL workers.
Directories bind an available loopback port; scripts use `runtime` from
`plugin/config.json` (default `elide` on PATH). Relative runtime paths resolve from
the plugin directory. The `serve` setting overrides the surface launcher.

The dashboard provides actual bound URLs, observed request status/latency, clickable
request details, bounded logs, stop and restart. Closing it stops the supervised
server process group. Runtime readiness/request events currently require
`Elide.serve`; other APIs, including `node:http`, expose process controls and logs
without guessed readiness or request data. Local OTLP trace inspection is described below.

`make test-serve RUNTIME=/path/to/elide` exercises static and runtime HTTP requests,
failures, restart and teardown in an isolated Tern renderer. Without `RUNTIME`, it
runs the static serving checks.

### Trace inspection

Local capture starts with the server. **Traces** opens a compact trace list beside
the selected request's waterfall and browsable span details. The server URL and
status stay visible. **Errors** filters failures; **Requests** returns to request history.
**Pause capture**, **Resume capture**, and **Clear traces** work live without
restarting the server or changing its application state or remote exporters.
Pausing retains the existing bounded history; closing the session releases the receiver.

The receiver accepts OTLP/HTTP protobuf and JSON (including gzip), with a 2 MiB
payload limit. Retention is bounded to 512 records, 4 MiB, and five minutes;
eviction, rejection and truncation are visible. Metrics, profiles and gRPC ingestion
are not included yet. Static server spans measure handler work through response
construction, not network delivery.

`make test-telemetry RUNTIME=/path/to/elide` checks real nested runtime spans,
correlated logs, trace rendering, preservation of a second exporter, repeated live pause/resume, clear, runtime state
continuity and teardown. `python3 tests/telemetry.py --static` checks the static server path.

### Tests

Choose **Run tests** in Tern and enter a project directory or test file, or type
`elide test` in any Tern terminal: the shipped binary negotiates the surface itself and
keeps plain output for reporters and redirected output. The surface provides live results, failure
filtering, original diagnostics, per-test output, source links, rerun and cancel.
It uses `config.runtime`; `config.test` optionally overrides the launcher path.
Inside a detected project, Tests attaches to a shared project host. Closing its view
leaves tests running; **Cancel** stops them explicitly. **View project test runs**
reconnects to recent results, and another view can observe the same run without
launching it again. Recent runs are selectable in the native UI.
Whole-project runs include JVM tests; individual paths remain explicit test filters.

**Run with coverage** collects a measured artifact for that invocation. The
**Coverage** tab shows file coverage and covered/uncovered line details, with branch
counters where the runtime supplies them. Select a line and follow **Open current
source** into Tern's native editor, then save and rerun. Reruns preserve the selected
run's coverage option; earlier measurements remain unchanged. JavaScript fingerprints
come from the text evaluated by Truffle. These panels show measured source versions;
they do not claim live buffer freshness or install native editor gutters.

Build the development shim with `make project` (`make link` does not build shims). `config.project`
can override the launcher and `config.project_state` selects a private host
directory. Development builds currently consume the shared `elide-project-session`
crate from the sibling Elide checkout, alongside the existing surface build dependency.

Raw reports are saved under the target directory's `.dev/reports/tests/tern/`.
Run the real Tern integration test with `make test-testing RUNTIME=/path/to/elide`.
Run `make test-sessions RUNTIME=/path/to/elide` for two-window attachment, live shared
results, duplicate-command protection, reconnect, rerun and cancellation checks.
`make test-project PROJECT=/path/to/project` opens an isolated desktop Tern window
and verifies native tab launches, REPL, serving, and tests in that existing project.
`make test-coverage RUNTIME=/path/to/elide` exercises coverage, native source/line
navigation, editing, reruns and paged agent reads in an isolated desktop window.

### Terminal integration

Inside a detected project, tabs take the project's name (names you give a tab win)
and the status bar shows the project, **Workspace**, and how the pane's last
`elide test`, `build`, `run` or `install` ended. Click the project segment for the project menu.
The **Elide project** widget (palette › Edit widgets…) shows the same in one chip: the project's
name, marked with how that command ended, and on hover a card with the outcome, a button that
runs it again, **Build**, **Test** and **Run**, the workspace and the project menu.
A failing `elide test` typed in a terminal toasts "Tests failed". Choosing `elide.pkl`
from the palette opens that project's workspace.

`elide build` in a Tern terminal draws Elide's Build surface on runtimes that have one.
On older runtimes, and for `elide javac` and `elide kotlinc`, the build lens shows the
compiler's errors and warnings as cards grouped by file, with counts and an **Open** link to
each location; `elide test --reporter=tap` shows a pass/fail summary with a table of results.
The build lens falls back to the raw output when nothing parses or the output is very large; the
TAP lens lists at most 5,000 results and counts the rest ("… N more"). After a
typed `elide build`, the status bar reads, for example, "Build failed · 3 errors, 1 warning",
and the workspace's Build button opens the full Build page when the runtime has one, as do
**Build project** and **Run project** in the project menu and the palette. Choosing Build, Run or
Install dependencies again while its page for that project is open focuses that page instead of
starting another. On a runtime without these pages the plain output stays until Enter.

**Profile next build** (workspace toolbar, project menu, palette) runs the build with
`ELIDE_BUILD_TELEMETRY=1`, so the runtime exports a Chrome trace and its Build page links it; a
destination already named in `ELIDE_BUILD_TELEMETRY` is kept, an off value is overridden for that
one build, and a rebuild on the same page is not profiled. After a typed `elide build`
whose report names an exported trace, the project widget's card gains a **Profile** row (**Open
build profile**, **Copy path**, and the file as a link) and the status line a **Build profile**
segment; **Open build profile** in the palette opens it for the focused pane. Only the build's
own report names the trace.

`elide install` in a Tern terminal draws Elide's Install surface on runtimes that have one: a
row per ecosystem with its packages and how many came from the cache, a bar per download, and
the resolved Maven graph as a tree. **Install dependencies**, in the project menu and the
palette, opens the full Install page in a new tab. After a typed `elide install` the status bar
reads, for example, "Installed · 12 packages, 3 downloaded". Run
`make test-installing RUNTIME=/path/to/elide` for the Install page in an
isolated window (it needs network access to Maven Central).

The workspace's Run button opens the full Run page (`elide run --surface=screen`) at the bottom,
beside the project terminal (beside the editor once that terminal is closed): status,
the build's tasks and compile errors, the program's output (kept in
`.dev/reports/run/tern/run-*/output.log`), **Stop** and **Run again**. The tasks sit above the
output and fold when the program writes its first line to standard output; the log takes the height the pane has
left and scrolls inside it, so the page itself stays put. An Android run's output, the app's
logcat, is drawn as records: time, thread, level, tag and the message in the level's colour,
wrapped to the pane; a narrow pane puts the message under its tag. Runtimes without the
page print plain `elide run` output instead. A typed `elide run` in a project draws inline too,
on a terminal of its own, so the program keeps stdin.
In a project that declares several Android or iOS applications, Run first asks which one to run,
listing the last one chosen first, and starts it with `elide run <application>`; dismissing the
picker runs nothing. A workspace member is asked about its own applications only. At a workspace
root Elide chooses the project first, so Run asks nothing there. An Android project is asked
before its device is prepared. Run `lua tests/apps.lua` for the listing's unit tests and
`make test-run-apps` for the picker in an isolated headless Tern.
In an Android project, Run first picks the device: the only attached one; with none, the
project's AVD, started headless (created from the project when missing; the Run page opens
as soon as the emulator holds the AVD, about a second, and Elide adopts it); with several, the project's AVD if it runs,
else a picker. A device whose pane is in another tab is left out, since another task is using
it there. If that device is the project's own emulator, Run asks before deploying to it, with
**Cancel** listed first. An iOS Run does the same: when another tab shows a booted simulator,
Run passes the remaining booted simulator (`--device=<UDID>`), asks when there are several, or
else uses the project's own simulator (`--simulator`). In a workspace with several Android
projects, Run first asks which one to run,
listing the last one chosen first. The Run page opens first and shows the build while the
emulator boots; once the build is done, the emulator's device pane
opens beside the editor, in the place of a Compose preview in that tab, and the Compose previews
in that tab close. A failed build shows no device pane. The project's AVD deploys with
`--emulator`, so Elide waits for the emulator Tern started; any other device with
`--device=<serial>`. Elide never opens an emulator window of its own. Runtimes without the Run
page show the device pane a few seconds after their output starts. Run
`make test-running RUNTIME=/path/to/elide` for the Run page in an isolated
window.
An `elide run` typed or scripted in an Android project gets its device pane too: every new shell
names the plugin's helper in `ELIDE_ANDROID_EMULATOR_LAUNCHER`, so any Elide command there that
boots an emulator (a typed run, a wrapper script, `elide build android-emulator`) starts it without
a window, and names a directory in `ELIDE_ANDROID_EMULATOR_ANNOUNCE` where Elide tells the plugin
which device it settled on, an emulator booted or already running or a connected phone, and which
pane asked; that device's pane opens beside it once the emulator shows a display or the phone's
screen is mirrored. It takes focus only when that tab is on screen: a run in another tab, such as
an agent's, never switches tabs. Elide still picks the device for these runs. If it picks a
device that another tab shows, the device's pane stays in that tab and a notice says so.
Shells opened before the plugin loaded keep Elide's own emulator window.
Run `make test-android-run RUNTIME=/path/to/elide
ANDROID_PROJECT=/path/to/android-project` for this in an isolated window (a Tern window, not
`tern serve`, whose shells run no `spawn` hook), and `make test-device-tabs` for the device panes
across tabs and the stop offer, with stand-in runtime and helper.

`elide://source`, `elide://debug`, `elide://tests` and `elide://help` links open a source line (in the
[source editor](#source-editor) for project sources), the debugger, project test runs or a help topic. Elide prints them; any program can, as OSC 8 hyperlinks.
Links that leave their project root are ignored. See
[the contract](docs/architecture.md#elide-links). Run `lua tests/links.lua` for the
parser's unit tests and `python3 tests/integration.py --runtime /path/to/elide` for the
lenses, links and status line in an isolated window.

### Source editor

**Open with Elide source** (from a file's menu) or **Open Elide source…** in the project
menu opens a project source file in Elide's own
editor: Tern's highlighting, undo and redo, auto-indent, indent and comment toggles, find
(⌃F), go to line (⌃G), soft wrap (⌥Z), save with ⌘S, and a reload when the file changes on
disk. Overlays appear when they can act: **Coverage** tints covered, uncovered and
partially covered rows from the newest coverage run (F5 runs one) while you keep editing, and **Debug** sets breakpoints with F9 and launches with F5,
then shows Resume, Pause, Stop and stepping controls (F5, F6, ⇧F5, F10, F11, ⇧F11) only
while a debug session exists, with breakpoint and paused rows tinted. Every editor of a project
controls the same target, and a pause in another file of the project opens that file at the
paused line in the Debug overlay. Switching overlays only
fades colors; no text moves. A hotness overlay will appear once
the project session records source-located profile samples. Files over 600 lines are shown without highlighting
to keep typing fast. `elide://source` links open this editor for sources inside a project.
Once a build has left a report, **Diagnostics** marks its errors and warnings: a gutter sign,
a tinted row, a dotted underline on the token and the message beside the line; F8 and ⇧F8
step through them. Java files open here too. The editor's tab shows when it has unsaved changes,
runs something it started or is paused at a breakpoint, Tern's inbox says so for an editor out of
view, and Tern asks before closing an editor with unsaved changes.
Run `lua tests/source.lua` for its text model and `python3 tests/source.py --runtime
/path/to/elide` for the editor itself. `make test-status RUNTIME=/path/to/elide` checks the editor's
status, the guard on closing unsaved text and the project widget in a headless Tern (no window opens).
`lua tests/diagnostics.lua` checks the shared compiler-output parser, and
`python3 tests/diagnostics_overlay.py --runtime /path/to/elide` checks the overlay, the
build lens, the status segment and the Build button.

### Built-in agent project tools

Carly receives a cached project hint and asynchronous exports:
`project_open(root)`, `project_read(binding)`, `test_run(binding, subject, command)`,
`test_cancel(binding, run)`, and `project_close(binding)` under `plugins.elide`.
Opening returns an explicit project binding; changing focused tabs cannot retarget
it. Reads renew the 60-second attachment lease and return bounded run/failure summaries.
Use a fresh UUID command for an intentional run and retain it for retries. Native
Tests views observe agent-started runs through the same project host.

`test_cover(binding, subject, command)` starts tests with coverage.
`coverage_read(binding, run, {})` lists measured files; pass `{file=N}` for the
zero-based file index's lines. Both forms accept `offset` and `limit` (maximum 100)
and return `next` for pagination. `project_read` includes coverage state and totals.

This bridge uses Tern's callable exports and local IPC. It does not claim WebSocket
MCP or automatic attachment to other agent harnesses. `make test-project` exercises
actual Carly Lua exports against native Elide and verifies visible results and retry
deduplication without invoking a model.

## License

MIT; see [LICENSE](LICENSE). The broker links the Apache-2.0 runtime crates named in
[`third_party/README.md`](third_party/README.md).
