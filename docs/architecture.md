# Architecture

```text
Tern window: palette commands
  → native REPL host: shared session controller + Tern Surface Protocol
    → short-lived elide-tern-broker request process (argument array + JSON stdin)
      → private Unix socket → persistent native broker
        → dedicated supervised worker per session
          → Elide SDK C ABI 1.1 / Cap'n Proto protocol 1.0
```

Native surface tabs open through `cx.layout:new_tab({cwd, command})`; the launcher
is the tab's initial process, never text sent into an interactive shell. The launcher
is the runtime itself: `elide test` and `elide serve` host their own surfaces, and
`elide tern <repl|project|debug> …` hosts the broker-backed ones, each negotiating TSP
on the pane's pty and exiting with status 2 outside Tern. `elide test` and `elide serve` typed into an ordinary Tern terminal
negotiate the same surfaces without the plugin. A host lens renders JSON output of
`elide project` and `--json` commands as a native tree; it never touches TSP surfaces. Launch
arguments are individually shell-quoted because this SDK field takes a command string.
Exercise this path against a desktop window with an isolated daemon (`make test-project`):
the in-process `tern serve` harness can exceed the synchronous launch call's plugin budget.

Project workspaces compose existing Tern primitives: `cx.docs:open` owns the file
editor, `cx:open` reveals the project in Files, `cx.layout` owns adjustable splits,
and an owner-tagged `cx.canvas` holds the action bar, split off the editor. Tern has no pane
size limit and keeps every split side at 10% or more, so the plugin caps the bar at 12% of
its split: on `focus`, `title` and `pane_closed` a taller bar (its editor closed, a divider
moved) is resized back to the minimum, and a bar left alone in its tab closes. It is still a
pane: floats are picture-in-picture cards with their own header, status line segments are
off by default, and Files header buttons show for every folder. The toolbar carries no test or
document model. Its persisted pane references and explicit project root let actions
survive plugin reloads without following an unrelated focused directory. Results
use native TSP launchers beside the editor. Closing a workspace uses Tern's ordinary
pane lifecycle; project-owned test runs retain their independent lifetime.

Tern's process API captures a process result and closes stdin after writing. It is
not an interactive native FFI or persistent pipe API. A short-lived request
client lets Luau use the existing asynchronous process API while the broker owns
persistent runtime state. Requests never interpolate guest code into a shell.
The socket is local and has no network listener. It lives in `/tmp/elide-tern-<uid>/`, an owned
0700 directory, named by a hash of the state directory, so long state paths still fit the Unix
socket path limit.
Same-user applications are inside the trust boundary.

The broker starts on the first request. Startup and lifetime locks prevent
competing brokers from unlinking a live socket. SDKs load lazily in workers;
the broker never loads the native library. At most eight sessions and sixteen
concurrent socket clients are admitted. A session has one serialized exchange;
concurrent calls to it return busy. Independent sessions run on independent
workers and cannot monopolize each other's runtime exchange lock. The broker's and its workers'
error output goes to `<state>/broker.log` (written afresh at each start), whose tail a failed
start quotes. Once its executable is replaced on disk (an upgrade), a broker removes its socket,
finishes the connections it has and exits; the next request starts the new build.

Each request uses Studio's four-byte little-endian framing. Requests are capped
at 4 MiB, responses at 16 MiB; socket reads/writes have deadlines. SDK exchanges
have a ten-second wall deadline including blocked pipe writes and reads.
Transport failure kills/reaps the worker and invalidates its session handles.
Guest-language errors preserve the session. Kernel IDs are decimal strings in
JSON to avoid Luau floating-point precision loss.

Workers have dedicated process groups. Timeout, close, and idle reclamation kill
the group, including SDK children that remain in that group. The worker watches
its broker parent and kills its own group if the broker disappears. This is
process lifecycle management, not an OS sandbox: native descendants can escape a
process group, and trusted code still has the SDK's granted capabilities.
Close removes the session immediately; an already-running exchange finishes or
hits its deadline before the last reference releases its worker. It is not an
instantaneous interrupt API.

The native REPL sends a discovery heartbeat every thirty seconds while open.
Sessions expire after two minutes without an SDK request, and an empty broker
exits after two minutes without clients. The native host closes sessions on exit. Idle reclamation is the backstop after a
crash. Runtime handles are not persisted; a new process starts new kernels.
History is stored by the shared REPL in SQLite; drafts live in the frontend.

## Compose previews

A Compose preview is one browser pane on its session's loopback page, which draws the toolbar,
the renderer's startup and failures, and the previews. Explicit palette/menu/workspace actions
pass a saved `.kt` path and project root to the window half (`open_compose` in
`plugin/window.luau`), which runs `<runtime> tern compose open` (or the `compose` launcher
override) through `tern.process.run` and
opens the page it prints beside the editor. A failure to start is a toast; there is no pane
before the page.

### Preview service

`open` validates the source, widens the root to the enclosing Elide workspace and asks that
workspace's preview service for a session: one `serve` process per workspace, Elide runtime,
JDK override and Komodo launcher. Its state file (`<cache>/compose-service/<hash>.json`, mode
0600) names its pid, loopback port and 256-bit control token; `open` posts to
`/<control>/open`, starts a detached `serve` when none answers (stderr to the `.log` beside the
state file) and retries for 15 seconds. `serve` claims the state file exclusively, so racing
opens start one service, and exits if no session opens within 30 seconds.

The service is part of the Elide runtime (`crates/cli/src/tern/compose` in `elide-dev/runtime`);
the plugin depends only on the `open`/`serve` command contract, the page URL and the loopback
endpoints below. Elide owns the project inputs, the build and the layoutlib runtime; Komodo
owns compilation, rendering and input. A refresh that needs inputs runs `elide build` of the
application's preview targets, resolves its classpaths, then starts (or reuses) one Komodo
language server per application and opens a protocol-2 `workspace-fir` preview session on it.
Nothing is painted before the build has confirmed the inputs. Unsaved editor texts reach
Komodo directly; an overlay of a source the live compiler does not compile suspends the
preview until it is saved. Pkl/root changes re-resolve the models and restart the stack;
resource, non-compilable and dependency saves rebuild; a save of the previewed file takes
the live path.

When its session ends the service keeps the stack for the keep-alive period (`--keep-alive`,
default 10 minutes; `0` stops it with the session). An idle frame clock requests a frame after
100 ms without one while a page is connected, so animation clocks keep advancing. **Stop
renderer**, SIGINT/SIGTERM and the keep-alive expiry stop the Komodo process group, remove the
state file and exit. Previews execute trusted project code, not sandboxed code.

### Page and pane protocol

The service's page server binds 127.0.0.1 on an ephemeral port and checks the
exact Host. The control path serves `open` and `ping`; each session has its own random
256-bit token path, and a new session (another file, another pane) retires the previous token.
Routes other than the page, its script and its WebSocket refuse requests carrying an `Origin`,
so the page cannot reach them; the WebSocket requires the page's Origin. The self-contained
page has a restrictive CSP and no third-party content.

|Route|Caller|Purpose|
|---|---|---|
|`GET /<token>/`, `client.js`, `events`|page|the page and its single WebSocket|
|`GET /<token>/info`|window|the session's workspace root and file|
|`GET /<token>/pane?after=<n>`|window|long-poll for page requests (`source`, `close`) and `retarget`|
|`POST /<token>/documents`|host half, window|editor overlays: `host` (Elide editors) or `native` (Tern editors)|
|`POST /<token>/retarget`|window|preview another file of the workspace in the same page|
|`POST /<token>/close`, `stop`|window, page|end the session; stop the service|

A retired token answers 410 with the reason. The window closes the page on `retargeted`
(another pane took the workspace's preview), `page-closed` and `closed`. After any other end
(Stop renderer, keep-alive expiry, a crash) the page stays and says so; with its socket gone,
its buttons set the address's fragment (`#start-<n>`, `#source-<n>`, `#close-<n>`), which the
window reads every second through the browser's `state` op. **Start previews** runs `open`
again and sends the same pane to the new session (`goto`); so does opening a preview of that
workspace. Closing the pane closes its session at once. A session also ends when its page has
been disconnected for five seconds, or when neither a page nor a pane poll has been seen for 15
seconds.

Tern native image nodes expose zoom but no raw pointer coordinates or key releases, so the
previews are a browser page. The window opens it with `cx.browser:call({op="open",
owner=editor, how="beside", profile="elide-compose"})`, adding `#light` or `#dark` when Tern's
theme pins one, asks the session's `info` for its workspace and file when it takes over a page
after a reload, and carries out the page's requests. Each plugin load takes over the compose
pages still open
(`window_start` runs once per window). `styles/compose.css` hides the browser's toolbar, load
bar and notes in browser panes whose website-data chip names `elide-compose`. That rule targets
Tern's internal `.kit-web-*` classes and `:has()`, which Tern 0.9.16 applies but its CSS
reference does not list; a Tern change can bring the toolbar back. The page draws the
pane's toolbar instead.

Window and host VMs do not share buffers. The window lists its sessions in kv
(`compose:sessions`, by window key: session URL to workspace root); the host half
(`plugin/lib/compose.luau`) reads the list on every Elide editor change, and every 500 ms while
it holds dirty editors, posting them to each session of their workspace (all of them to a new
session), one request in flight, until a post finds the session ended. Native file editors belong to the
window VM: for each open page, every 100 ms while sessions exist (no native edit event or
revision is exposed), the window reads the dirty Kotlin/Java editors of that
workspace through `cx.docs:read` and posts them with `replace: true` when they changed.
Saved/closed buffers drop their overlays; neither path writes source files. Malformed or
oversized captures post an error, which suspends the preview instead of rendering disk
contents. A session waits up to 250 ms for its first native post before it renders. Opening a
preview while one of the workspace runs posts `retarget` to it instead of opening a pane.

The page receives `gallery` (order, live and keyboard cards), `image` (one card's frame),
`status`, `file`, `reset` (input released; cards stay interactive) and `invalidate` (no card
takes input until the next gallery). A shown gallery goes out at once, unchanged cards
excepted; pushed frames go out at most every 50 ms, newest per card, with transport
backpressure. Galleries allow 32 cards, 8 MiB per PNG, 32 MiB in total and 4096 pixels per
side. Input carries an epoch; stale events are dropped and held pointers and keys released.
Pointer moves reach a card only while it holds the pointer. Browser blur/visibility changes
release input too; pointer capture retains drags outside the image; displayed coordinates are
scaled to PNG pixels. Android layoutlib accepts touch events, so wheel bursts become paced
touch drags. Keyboard support is capability-gated. Inspector and agent protocols are not
exposed.

## Android devices

`plugin/lib/android.luau` owns a window canvas and the standalone palette commands.
Project menu/workspace actions pass their explicit root; global commands deliberately
omit it. The manager runs the bundled `elide-tern-android` JavaScript using the selected
Elide with `--ignore-version --no-env --no-properties`, and `ELIDE_SURFACE=off` so a display in
a pane is not hosted on Elide's Run page, and argument
arrays and JSON responses. Project resolution evaluates manifests through Elide and
uses shared core decoding/SDK lookup; it does not resolve classpaths or build application
code. Ambiguous Android workspaces return structured member choices for the native picker.
Configured AVD creation delegates to Elide's inspected `android-avd` target.

`android/sdk.ts` invokes SDK-local `emulator`, `adb` and `avdmanager`. Creation uses
installed images and known hardware profiles, never `--force` or automatic SDK installation.
Running instances are associated with AVD names through `adb -s SERIAL emu avd name`;
`list` also reports non-emulator `adb devices` entries, named from `ro.product.*` once ready.
Stop targets one serial; a provided name must match. Delete rejects running, unidentified
or locked AVDs. Emulator launch detaches with an owned diagnostic log, detects startup
failure and leaves successful instances running independently of the UI.

`android/display.ts` runs in a terminal pane and draws a `Device`: frames, touches as
fractions of the latest frame, wheel notches, keys, paste and toolbar buttons. It takes a
`Connect` function and calls it only once the terminal is set up, so connecting (and with
`display --start`, starting the emulator) runs inside the view: until the first frame it
centers the device's name, an indeterminate bar, the reported step with elapsed seconds, and
wrapped notices. The bar is a track and a segment image sent once; a 16 ms timer re-places the
segment at a pixel offset (`X=`) along an eased sweep, and text redraws only when the elapsed
seconds change. A failed connection stays on screen until the view closes,
then exits 0; closing while connecting aborts it, and `AndroidSdk.start` then kills the
emulator it launched. The display queries the terminal for kitty graphics, SGR pixel mouse
(1016), the kitty keyboard, cell/window pixel sizes and its foreground/background colors
(OSC 10/11); without graphics or pixel sizes it exits with a message and the pane stays
open. Each frame is one kitty `t=f` temp-file transmission (inline base64 when the terminal
cannot read the file), with one frame in flight until acknowledged. Tern gets cell reports:
it reports a rounded cell size but lays images out in its real cells. Keys go to the device
as whole presses with their modifiers, so no terminal release report is needed and no key
stays down.

`display --frame device|rounded|raw` (the plugin passes the `android:frame` value from
`tern.kv`) chooses how the screen is drawn. Each `Device` reports a `Model` after `open`:
its natural display size, the AVD's `hw.device.name` and skin directories (from
`hardware-qemu.ini` and `config.ini`), or a phone's `ro.product.device` and
`ro.product.model`; every frame carries its rotation in counterclockwise quarter turns.
Outside `raw` style the view also calls `Device.shape()`: an emulator waits for boot, turns
on the image's `com.android.{internal,systemui}.emulation.<profile>` overlays (turning off
another profile's) when the image has them, as the emulator does for a skin shown in its own
window, so the device lays out around the frame's corners and cutout; both device kinds then
report the `RoundedCorner` radius and the cutout (`CutoutPathParserInfo`: Android's cutout
specification, an SVG path with `@left`/`@right`/`@dp`/`@bottom` markers, flattened by
`parseCutout`) from `dumpsys display`. Generic frames use that radius (square without one)
and paint the cutout black over the screen, so they show the phone's real screen shape and
never hide what the device draws in its corners; a shape that
arrives after the first frames lays the view out again. In `device` style the art resolves
first and `Device.shape(frame)` gets the shape its display mask leaves visible
(`measureMask`: the corner radius from where the corner art crosses each diagonal, camera
blobs as the solid islands of the top tenth). `shapeMismatch` compares it with the reported
shape: radii by presence only (Google's own skin and overlay pairs differ by up to 40 %), a
cutout by whether it covers each blob's centre. Only on a cutout mismatch the emulator
fabricates framework overlays as root (`su 0 cmd overlay fabricate`, named
`tern_<profile>_cutout`, `…_cutout_rect`, `…_cutout_fill`, reused once they exist) with
`cutoutSpec`'s ellipse for `config_mainBuiltInDisplayCutout`, its rectangle approximation and
`config_fillMainBuiltInDisplayCutout`, turning off any generic
`com.android.internal.display.cutout.emulation.*`. `fabricate` takes strings and integer
types only (`dataType` 16–31), so a dimension such as `rounded_corner_radius` cannot be
added; what the device still does not report, or an image without root, becomes a notice in
the pane. In `device` style `android/skin.ts`
resolves the art once; the art and the corners are awaited for at most 3 s together
(a slower download carries on and fills the cache): a matching local skin directory first,
else AOSP's device art: `android/frames.json` (written by `scripts/import-frames.ts` from
Android Studio's `device-art-resources` at one commit, with the codenames and model names of
`android/frame-devices.json`) maps a profile id, codename or model name to its frame's
postures; the first whose display has the model's shape is downloaded file by file from
gitiles at that commit (`?format=TEXT`, base64), verified against the index's SHA-256 and
cached under the user cache directory by hash.
`android/layout.ts` parses the emulator's skin `layout` format for both. The helper decodes
PNG and WebP to RGBA; opaque screen areas of old skins are cleared and
the display mask (camera cutout) composited in. The view asks the device for a stream sized
to the frame's display in the current rotation, then draws the frame as a second image
(`i=2`, `z=1`) over the screen, its hole one pixel inside the screen's edge so the two never
show a seam; it is rendered (rotated, box-filtered) only when the frame size, rotation or
pane changes. Skins with a display corner radius, `rounded` style and generic frames send
the screen as RGBA with antialiased corners; art that names no radius (Xcode's chrome) rounds
the screen to the radius the device reports. Touch mapping uses the screen's position alone,
so the bezel takes no touches.

The bottom three rows are a toolbar. Back, Home and Recent apps sit in the pane's center,
Power and the volume keys left of them, then rotation and Close right, groups set off by
separators; notices take the middle row left of the bar. Behind the buttons lies one panel
image, only as wide as they are plus a column each side and placed under them (`z=-1`): a
translucent rounded fill with a thin outline, the separators drawn into it.
Each button is one kitty image spanning the rows: `android/icons.ts` draws Tern-sized quiet
buttons (28 px box, 6 px radius, 16 px line icon at Tern's 17 px cell, scaled by the reported
cell height) in the terminal's foreground color, stroking 24-unit polylines with round caps
and joins, and adds the rounded background for hover and press. Any-event mouse tracking
(1003) drives those states; a button acts on release over itself. A rewritten slot is placed
again, since terminals may drop an image whose cells change. Close, SIGHUP or the device's
exit restore the terminal; a device that stopped or left ends with status 0.

`android/emulator.ts` drives emulators started by this helper. `android/grpc.ts` finds the
emulator by its own `pid_<PID>.ini` advertisement, whose gRPC port and console token exist
because `start` passes `-grpc-use-token` (with `-no-window`), and calls it through
`elide-tern-broker grpc PORT` beside the script, since Elide's `node:http2` has no client. The
broker (`crates/broker/src/grpc.rs`) speaks plaintext loopback HTTP/2 with the token as bearer,
reads that token from stdin and ends with it. `streamScreenshot` sends RGB888 frames scaled to the
pane; touches map to the native portrait display through the frame's rotation. Keys use
`streamInputEvent`; paste sets the device clipboard, then sends Ctrl+V. Toolbar buttons send
hardware keys and `setPhysicalModel` rotations. An AVD without `hw.keyboard` has no guest
keyboard device, so the view drops keys and says why; `create` enables the setting.

`android/mirror.ts` mirrors any other serial over adb, installing nothing. With `ffmpeg` on
the host's PATH, `screenrecord --output-format=h264` streams from the device's hardware
encoder, sized to the pane in steps of 8, and ffmpeg decodes it to RGB (no probing, one
thread each side: a frame-threaded `rawvideo` encoder alone holds one frame back). ffmpeg's
parser releases an access unit only when the next begins, and screenrecord sends one only on
a screen change, so a 4 ms pause in the bytes ends the unit with an access unit delimiter; if
the next bytes don't open a NAL unit, the pause split a unit and the recording restarts from a
key frame. If the encoder rejects the size, the recording retries at screenrecord's own
1280 fallback, then uses frames. Without ffmpeg, `--output-format=frames` writes
length-prefixed RGB888 frames (width, height, stride, depth header): each is read back with
`glReadPixels` and written raw, one at a time, so once screenrecord falls behind,
SurfaceFlinger blocks on its BufferQueue and the device's own frame rate drops. Those frames
are capped at 360k pixels and scaled up on the host, and the pane suggests installing ffmpeg.
Either recording stops after its three-minute limit and is restarted. A once-a-second
`dumpsys display` poll reads display 0's logical size and rotation and restarts the
recording when the shape changes. Input runs as
`input` commands in one `adb shell`, whose exit ends the view. Every command starts a process
on the device, so a press becomes one `tap` or `swipe` on release; typed text is coalesced
into `input text`; Android 13+ gets `keycombination` and `mouse scroll`. Rotation uses
`wm user-rotation lock`, else the `user_rotation` setting after auto-rotate is turned off.
Any live child keeps the process, and with it the restored, blank pane, alive. So a restart or
close kills ffmpeg with SIGKILL: waiting on an idle stream it ignores SIGTERM, its read
restarting. Closing the view, also while it connects, kills the adb queries in flight and gives
the input shell 500 ms to run what is queued before killing it.

The plugin opens one display pane per device (`exec` of the helper), split beside the pane
it replaces. `cx.layout:split` is synchronous, and the first pane a Tern process launches with
a command waits there while Tern reads the login shell's environment (about a second for an
interactive zsh; with `SHELL=/bin/sh` the same split takes 25 ms). That can exceed the
`canvas_action` wall budget, and Tern then aborts the handler as the split returns; the plugin
records the pending launch before splitting and finishes it from the new pane's `pane_created`
event (recording it, closing the replaced panes). The pane replaces an open
Compose preview (the `elide.compose` block, or the live page browser pane that replaced it; the
current tab's first), else the manager it was
chosen in; showing a device that already has a pane swaps that pane into the place. A device
pane takes the focus only when its tab is the one on screen (the focused pane's): the split and
swap pass `{ focus = false }` and `cx.layout:focus` is skipped otherwise, since revealing a
pane in another tab switches to that tab. **Start** opens
`display --name NAME --start` (with the manager's `--sdk`, `--root` and `--runtime`), so the
pane appears before the emulator does. Run opens its page first: `android.run_device` plans
the device (`--emulator` for the project's AVD, which Elide adopts and waits for; a stopped one
is started with `start --held` first, which returns once the emulator holds the AVD's
`hardware-qemu.ini.lock`, about a second and well before adb lists it: Elide adopts an emulator
holding the AVD rather than booting its own copy, and the device pane finds it by name;
`--device=SERIAL` after `wait` otherwise). Devices whose recorded pane lies outside the tab on
screen (`held`, parked panes included) are left out of that plan; the project's AVD held so
gets a Cancel-first question instead of being adopted.
`android.follow` records the pane ids before the page's split; the page's pane (or its
`pane_created`, when the split aborted the hook) is then polled every 500 ms with
`cx.session:surface`. The Run page keys its progress bar `program` (`main.activity.program`)
once a build in its stream finished successfully: an Android `elide run` builds the APK, then
deploys in a second build. The device pane then opens beside the editor the Run acted on, in
the place of a Compose preview in its tab, closing the other previews in that tab. The page itself opens right
of the workspace's bottom terminal (the toolbar hands actions that terminal), else right of the
editor. A page showing its summary (`main.activity.summary`) ended without a finished build,
and so did a pane that closed or
exited: no device pane. A pane without a surface 3 s after it opened is plain output, and gets
the device pane then. An Elide command run any other way reaches the same pane through Elide's
announcement. The host half's `spawn` hook sets two variables in every new shell:
`ELIDE_ANDROID_EMULATOR_LAUNCHER`, the helper's `start --held --name` as a JSON array, which Elide
runs (AVD appended) instead of booting its own emulator unless `--window`/`--no-window` was
passed, so the emulator advertises its token gRPC endpoint; and `ELIDE_ANDROID_EMULATOR_ANNOUNCE`,
`<plugin data>/android/started`. Once Elide settles on an emulator, one it booted or one already
running that it adopted, it writes `<AVD>.json` there, `{name, serial, pane, sdk, time}` with the
asking shell's `TERN_PANE` and the SDK it used (written aside and renamed; no pane, no marker); on
a physical device it writes `@<serial>.json` (serial percent-encoded), `{physical, serial, pane,
sdk, time}` without `name`, which a plugin knowing emulators alone drops. Each window reads the
directory every second (`android.watch_started`) and claims the markers naming one of its panes:
it runs `list` (through the marker's SDK unless `android_sdk` is configured) every 2 s, up to 30
times, until that AVD has a serial and advertises a display, or that phone is listed in state
`device` (an `unauthorized` one waits for the user to allow USB debugging), then shows it beside
that pane as Run's is (a pane already showing it in that tab is swapped into place; one in another
tab stays there, with a toast, since that tab's work owns it; a phone is mirrored over that
SDK's adb); a failing `list` says so in a toast. A marker no window claims within 120 s is
deleted. An emulator with a window of its own or started by another tool without a token gRPC
endpoint gets no pane.
Display panes are recorded per AVD name or physical serial (pane, name, serial) in
plugin kv under the window's key, so a reload still knows them; panes are matched by
the title the display sets (`NAME`, `SERIAL`, then `NAME · SERIAL`), and a saved id whose pane
now carries another title is dropped. On `pane_closed` for an emulator's pane, the plugin
runs `list` and, if that AVD still runs, offers to stop it; the last answer, kept in plugin kv
(`devices:close-choice`, shared with simulators), is listed first and checked. No plugin code closes display
panes. The manager uses quiet icon-only `ui.button`s with tooltips; below the list one line
counts virtual devices (and running ones) and connected physical devices, or says how a phone
appears. Other text shows only for warnings and errors.

The devices widget (`tern.chrome.widget("devices", …)` in `android.luau`, `elide/devices`) lists
into a manager state without a pane (`widget`): `render` on it calls `tern.chrome.refresh()`,
and the widget's `render` formats it with `plugin/lib/devices.luau`, a pure module in the subset
Luau shares with Lua 5.4 (`tests/devices.lua`): the chip, the platform's mark, and the card. The
card's button ids are the manager's `canvas_action` acts, so `widget_action` runs the same
`perform` on the widget's state; `manager` opens the manager. Tern draws a plugin card 296 px
wide with each button as its label and no attribute naming it, so `styles/devices.css` widens
the card (`.wgc[data-widget="elide/devices"]`) and paints each button's icon
(`assets/card/<icon>-<theme>.svg`, backgrounds since Tern loads plugin images no other way) from
its row's `data-tone` and its place in the row; `devices.luau` sets tones and button orders to
match, and `tests/devices.lua` pins them. The card keeps its 32 rows by dropping the other
platform's devices first. The last run's device is recorded once a marker's device is listed
(`ran`), as `devices:last-run` in plugin kv, shared by every window; it picks the platform shown
and stands in for the project's device, which the plugin does not resolve. The widget lists
through `android.watch_started`'s timer while Tern renders it (`widget.wanted`): every 15 s, or
at the next tick after a run, a manager action or a refresh (`touch`). Its Android `list` runs on
a throwaway state with its own failure handler (no toast per poll), its iOS list with
`ios.refresh(…, quiet)`, so neither marks clicked actions busy.

## iOS simulators

`plugin/lib/ios.luau` adds an iOS section to the device manager canvas `android.luau` owns
(`M.install` hands it the manager's `button`, `device_row`, `render`, `alive`, `show`,
`simulator_pane`, `screen_tab`, `held`, `offer_close`, `entries`, `frame_style`, `local_host`,
and the devices widget's `ran` and `touch`), its five palette commands, and the stop offer when a
simulator pane closes. Its `list` runs beside the Android one, so a missing Android SDK leaves
it working. Display panes go through `android.luau`'s `show` with `{ ios, udid, name, start }`,
recorded under `ios:<UDID>` and matched by the title `NAME · <8 UDID digits>`. A run's simulator
takes the place of a simulator pane in the run's tab only. Elide's announcement
(`<plugin data>/ios/started/<UDID>.json`) opens a pane only once `list` shows that simulator
booted, so a marker naming one `simctl` does not know (a unit test's made-up UDID, or one shut
down or deleted since) opens nothing. Elide runs an iOS app on the one
booted simulator whatever it shows, so `ios.run_device` names the device for Run when a held
simulator is booted: the one other booted simulator (`--device=<UDID>`), a picker between
several, or `--simulator` (the project's own).

`ios/main.ts` (`dist/elide-tern-ios`) wraps `xcrun simctl` (`ios/simctl.ts`): list, runtimes,
create, boot with `bootstatus -b`, shutdown, delete, the device type's framebuffer-mask PDF
from its `profile.plist`, and Xcode 27's Device Hub check and repair (`notifyutil` on
`com.apple.coredevice.dtuhidd.active`, then a `backboardd` kickstart). `display` runs
`android/display.ts` with `SimulatorDevice` (`ios/simulator.ts`) and the navigation buttons
Home and App Switcher; the view takes its navigation buttons from the caller.

`list` also reads paired iPhones and iPads from `xcrun devicectl list devices --json-output`
(`ios/devicectl.ts`; the JSON goes to a temporary file only): platform `iOS`, `connected` when the
tunnel is up or a transport (USB, network) is present and the tunnel is not `unavailable`,
`disconnected` otherwise, `unpaired` before the device trusts this Mac. A failing `devicectl` (Xcode
before 15) becomes a warning; the simulators stay listed. The manager shows these rows without
actions: Elide runs iOS apps on simulators only.

`SimulatorDevice` drives `dist/elide-tern-ios-screen` (`ios/screen/*.swift`, compiled by
`scripts/build-ios.ts` with `swiftc`, no package manifest). The helper loads CoreSimulator and
SimulatorKit at run time, takes the largest framebuffer IOSurface, scales and turns it with
CoreImage and writes RGB888 frames (`u32le length`, `u8 kind`: 1 hello JSON, 2 frame, 3 notice)
on stdout, at most 60 per second and only when the surface's seed changed or a command forces
one. Commands arrive as JSON lines: `stream`, `mask`, `touch` (one finger through the IOHID
digitizer path, two through the Indigo mouse path), `key` (HID page 7 with modifiers), `button`
(Home and Lock as legacy buttons, volume as consumer-page HID), `rotate` (a PurpleEvent
orientation message) and `close`. Indigo calls run on the main thread. The mask PDF yields the
corner radius and the sensor housing (flood fill from the corners), discarded when implausible.
Wheel notches become one paced drag in `SimulatorDevice`, and Ctrl maps to Command.

In `device` style a simulator's frame is its own (`Device.skin`, which `frameArt` in
`android/display.ts` prefers over `resolveSkin`): `ios/chrome.ts` reads the device type's
`profile.plist` (`chromeIdentifier`, `mainScreenWidth`/`Height`/`Scale`, `framebufferMask`),
finds the `/Library/Developer/DeviceKit/Chrome/*.devicechrome` whose `chrome.json` has that
identifier, and runs the helper's `--chrome` mode (`ios/screen/Chrome.swift`). It draws the
corner, edge (stretched, clipped to their page boxes) and bottom-centre button slices at the
screen's scale around a screen of `mainScreen` pixels plus `images.sizing`, then cuts the screen
out where the framebuffer mask shows it (the slices are opaque underneath, since Simulator draws
the screen over them) and writes straight-alpha RGBA plus a JSON layout. Renders are cached
under `device-frames/ios/<identifier>-<w>x<h>@<scale>.{rgba,json}`; a render whose art does not
fill its layout is not kept.

## Window integration points

The window half also plugs into Tern's chrome, events and routes. Formatters have a 4 ms budget
and event and route handlers 50 ms, so they read only state the asynchronous project probe already
cached. The probe itself (`<broker> project-root <path>`) starts on `focus`, `cwd` and
`command_finished`, at most once per pane and path every 30 s; after a command a "no project"
answer is asked again (the command may have created `elide.pkl`). Without a configured broker on
disk no probe starts; palette commands then say what is missing.

- **Chrome.** `tern.chrome.tab_title` names a tab after the detected project of its
  focused pane, unless the user named the tab. `tern.chrome.program_icon("elide",
  "bolt")` gives `elide` panes their own icon. The status segment opens the project
  menu on click (`plugin.elide.project`) and is followed by the last `elide test`,
  `build`, `run` or `install` outcome in that pane, while the pane is still in the project it ran in.
  `tern.chrome.widget("project", …)` offers the widget bar the same facts as one chip
  (`elide/project`, placed by the user): `project.widget` renders the project's name with the
  outcome's icon and tone and a hover card (Tern 0.9.27) of three rows, the project (its name
  links to `elide.pkl`; **Workspace**, **Actions…**), the last outcome with a button that runs
  the command again, and **Build**, **Test**, **Run**. A button's id is the action:
  `widget_action` detects the focused pane's project and runs it as the palette command does.
- **Events.** `command_finished` recognises `elide test|build|run|install` lines (leading
  `VAR=value` words skipped, quoting not interpreted), records the outcome and calls
  `tern.chrome.refresh()`. A failing `elide test` (status 1 to 127) toasts "Tests
  failed" with the subject words, or the pane's directory when there are none;
  statuses from 128 up are interrupts and stay quiet.
- **Opens.** The workspace route redirects only `files` opens inside a workspace tab
  into its editor. `palette` opens are left to Tern (the control socket's `file open`
  arrives that way, and claiming it broke `tests/coverage.py`), except `elide.pkl`:
  chosen from the palette, it opens that project's workspace, or focuses the open one.
- **Lenses.** The host half adds `build` (`elide build`, `elide build *`, `elide javac *`,
  `elide kotlinc *`) and `tap` (`elide test --reporter=tap*`, `elide test * --reporter=tap*`)
  beside `json`. Each keeps at most 20,000 lines and 4 MiB and falls back to raw output
  beyond that. `build` parses with `plugin/lib/diagnostics.luau` (below) and shows a count
  line, then one `section` per file (path relative to the command's directory, toned error,
  warning and note counts) holding `tern.ui.diagnostic` cards (excerpt, notes and
  suggestions) and an `Open File:line` link to `elide://source?path&line&col`; 200 cards
  at most, then "… N more". With no diagnostic it shows raw output. Under a runtime with the
  native Build surface, `elide build` in Tern draws that surface instead (`elide build
  --inspect` its task list: projects, then tasks folding their options, each with a play
  button that opens `elide://build` inline or builds in place on the full page), and the
  lens only sees plain output (older runtimes, `elide javac`, `elide kotlinc`). Likewise
  `elide project info` draws the runtime's Project page (header, location, a workspace
  root's members, the report's sections), read from `elide project info --format=json`:
  inline, its Build tasks button and member buttons link `elide://tasks` and
  `elide://project`; on the full page (the project menu's and palette's **Project info**)
  they open the task list or the member's page in place, and `q` returns. `tap` shows
  `tern.ui.test_summary` and a table of top-level `ok` / `not ok` lines (5,000 rows at most)
  with each failure's YAML `message`.

### `elide://` links

`tern.route.link` claims every `elide://` URL, whether it is an OSC 8 hyperlink in a
terminal, an `href` in a surface, or a URL opened through `cx:open`. This is the
contract Elide emits against:

| URL | Effect |
| --- | --- |
| `elide://source?path=<abs>[&root=<abs>][&line=<n>[&col=<n>]][&overlay=<mode>]` | Opens the Elide source block on the file at `line` when it is a JavaScript, TypeScript, Python or Kotlin source in a known project (`root`, or a detected project containing `path`) and the plugin is configured, in `overlay` (`none`, `coverage`, `debug` or `diagnostics`) unless the block remembers another; otherwise opens the file in Tern's editor at `line`. |
| `elide://debug?root=<abs>&path=<abs>[&line=<n>]` | Launches the project debugger for `root` with `path` as its source. |
| `elide://tests?root=<abs>` | Opens the project's test runs for `root`. |
| `elide://help?topic=<slug>` | Runs `<runtime> --ignore-version help elide://help?topic=<slug>` in a new pane beside the link's pane (a new tab when the link came from no pane); `elide help` resolves the URL to its topic. |
| `elide://build?root=<abs>&target=<task>` | Runs `<runtime> --ignore-version build [--surface=screen] <task>` for `root` in a new pane beside the link's pane (a new tab when the link came from no pane): the task's Build page, or its plain output on a runtime without one. The task rows of `elide build --inspect` link here. |
| `elide://tasks?root=<abs>` | Runs `<runtime> --ignore-version build [--surface=screen] --inspect` for `root` beside the link's pane: the project's Build tasks page. The Build tasks button of an inline `elide project info` links here. |
| `elide://project?root=<abs>[&path=<abs>]` | Runs `<runtime> --ignore-version project info [--surface=screen]` in `path` (a workspace member of `root`, which must hold `elide.pkl`), else in `root`, beside the link's pane: that project's Project page. The member rows of an inline `elide project info` link here. |

Rules, implemented by the pure parser `plugin/lib/links.luau` (unit-tested by
`lua tests/links.lua`) and checked by the window route:

- Keys and values are percent-decoded (`%20`, `%CE%BB`). `+` is a literal plus, so
  encode spaces as `%20`. Unknown keys are ignored; a repeated known key, a malformed
  escape or a decoded control character rejects the URL. Fragments are not allowed.
- `root` and `path` must be absolute with no empty, `.` or `..` segments (a trailing
  slash is dropped), and `root` cannot be `/`. `line` and `col` are positive integers;
  `col` needs `line`.
- Paths are compared as written, so emit canonical (symlink-resolved) paths, as the
  project probe reports roots: `/tmp/x` does not match a root at `/private/tmp/x`.
- `path` must lie strictly inside `root`. A `root` must contain `elide.pkl`, and it is
  trusted only when this window detected that project itself (`links.known`): a link's
  text can be anything, such as an OSC 8 hyperlink in `cat`'s output. For any other root,
  `debug`, `tests`, `build`, `tasks`, `project` and a `source` link that would attach the source block show a
  picker naming the root, and act only when the user chooses to open it. Without `root`
  (`source` only), `path` must lie inside a project this window already detected. The
  linked file must exist. Links act on local hosts only.
- A rejected `elide://` URL is claimed and dropped with an info toast, so it never
  reaches the system's URL handlers; every other scheme returns `nil` to the next route.
- `help` takes no path or root. `topic` must match `[a-z0-9][a-z0-9-]*` after
  percent-decoding and is at most 128 bytes; anything else is rejected like any other
  malformed link. The command line carries a URL rebuilt from the validated slug, never
  the URL as received, and the runtime is the one `config.runtime` names. Elide's native
  help surface puts these links on its internal `href`s, so its own navigation arrives
  here rather than at the program.
- `build`'s `target` is at most 256 bytes after percent-decoding, holds no whitespace and
  does not start with `-`, so it reaches the command line as one task, never an option.
- Limits of this version: `col` is validated but not applied (`cx.docs:open` takes a
  line only), `debug`'s `line` is validated but not applied (the debug launcher takes
  no breakpoint), and confinement is lexical: `tern.fs` cannot resolve symlinks, so a
  symlink inside the project that points outside it is followed.

`python3 tests/integration.py --runtime /path/to/elide` drives the lenses, links (through
`tern ctl open-url`, the path the system takes), chrome and `command_finished` in an isolated
desktop window. Plugin lenses need the daemon-backed window; the in-process `tern serve`
harness shows built-in lenses only.

### Source block

`elide.source` is Elide's code editor: a host-half plugin block (`plugin/host.luau`) over a pure
text model (`plugin/lib/buffer.luau`) and helpers (`plugin/lib/source.luau`), both unit-tested
under plain Lua by `lua tests/source.lua`, non-BMP text included. Tern draws every pane from the
surface node tree, so no foreign editor widget can be embedded; the block owns the text and draws
it in Tern's `editor` node with `lang`, a per-line `gutter`, `virt` notes and `decor` ranges.
Offsets are UTF-16 code units.

- **Arguments.** The absolute file, then optionally the project root, a one-based line (may be
  empty) and the overlay to open in (a restored block keeps the overlay it last showed). Without a
  root the block looks for the nearest `elide.pkl` above the file.
- **Opening.** `elide://source` (above), the project menu's **Open Elide source…** and the
  `plugin.elide.source` command
  (the focused file, else a prompted project path), and "Open with Elide source" from the `files`
  globs in `plugin.toml`. It is not in the palette: it always needs a file.
- **Editing.** The block opts into the `edit` and `undo` features. With Tern's native editing on,
  clicks, drags, ⇧-arrow selection, plain ↑/↓ and ⌘←/⌘→ arrive as `edit` events and Tern draws
  its own selection; everything else, and every key with native editing off, is handled by the
  block: typing and paste, Enter with the line's indentation (one unit more after `{`, `[`, `(` or a
  colon), Tab/⇧Tab indent and outdent (selected lines, or a unit at the caret), Backspace/Delete
  (⌥ or Ctrl for words, ⌘ to the line start; Backspace in leading spaces goes back to the indent
  stop), arrows with ⇧ selection drawn through `anchor`, ⌥/Ctrl word moves, Home (first non-blank,
  then column 0), End, ⌘←/⌘→, ⌘↑/⌘↓, Ctrl+Home/End, Page Up/Down, ⌘A, ⌘C/⌘X (the line without a
  selection), ⌘/ to toggle `//` or `#` comments, ⌘Enter for a new line below. The indent unit is
  the file's own (a tab, or its smallest space indent). Undo and redo (⌘Z, ⌘⇧Z, Ctrl+Y, or Tern's
  `undo` event) keep up to 1,000 steps; consecutive typing within a word is one step. Native
  selections are Tern's, so Tab and ⌘/ with a native selection act on the caret line only.
- **Saving and the disk.** ⌘S (or **Save**) writes through `tern.fs.write`, keeping the file's
  CRLF or LF endings, and asks before overwriting a file that changed on disk since it was loaded.
  Unsaved changes show as an **Unsaved** badge, a **Modified** status segment and a `●` in the
  pane title. `tern.fs` has no `stat`, so the block re-reads the file every 2 s and compares it with
  the text it last loaded or saved: a clean buffer reloads (as one undoable step, with a toast), a
  dirty one gets an error-toned confirm strip in the dock (Reload with Enter, keep editing with
  Escape). Running coverage or launching the debugger with unsaved changes asks to save first
  (accent strip, **Save and run**/**Save and launch**). Escape backs out one layer (confirm strip,
  find or go-to-line, the overlay) and then closes the block, asking first when there are unsaved
  changes. Tern has no block-close hook, so closing the pane itself cannot ask; unsaved text up to
  64 KiB is kept in the block's saved state and restored as one undoable edit after a plugin reload
  or daemon restart.
- **Find and go to line.** ⌃F or ⌘F opens a find field in the dock (`input` with the search icon;
  in the desktop harness ⌘F did not reach the block, presumably taken by a window binding, so
  the harness uses ⌃F). Matches are
  `mark` decorations (the current one `mark accent`), case-insensitive unless the query has a
  capital, at most 2,000; Enter and ⇧Enter select the next and previous match; Escape closes it.
  `/` is not a find key, because it types a slash in the editor. ⌃G opens go to line
  (`line` or `line:column`). Program moves (find, go to line, a new debugger stop, a linked line)
  set `topline` for one frame; otherwise Tern keeps the caret in view.
- **Chrome.** The block is laid out like an IDE editor and shows a control only when it can act.
  One toolbar row at Tern's `md` height: a `path` `breadcrumb` (project and file, the folders
  between folded into "…"; a parent crumb opens that folder), a `warning` `●` while dirty, and the
  overlay's state `badge` ("Paused at 9", "80% covered"); at the right the overlay switch (only the
  overlays that can act: Coverage with a project, Debug with a project and a JavaScript, TypeScript
  or Python source; Hotness is hidden while no profile data exists; nothing when only None is left),
  the overlay's controls, an editor well of icon buttons (Save `save`, only while dirty and then the
  screen's `primary` unless an overlay shows its own; Find `search`; Go to line `hash`; Soft wrap
  `corner-down-right` with `on`; Edit in Tern `open`, the escape hatch to Tern's own editor) and a
  `keyboard` `menu` listing only the shortcuts that act now (its rows run them). The editor well
  shows its shortcuts in tooltips and that menu. Split panes (under about 150 columns) get a compact
  row so it does not wrap: the overlay switch becomes a well of icon toggles (None `eye-off`,
  Coverage `list-checks`, Debug `bug`, the active one `on`; a `menu` was tried, but in the harness a
  click on its row only closed it), the editor well keeps only Save (its commands stay in the keyboard menu), the debugger's keycaps move
  into the tooltips, and the state badge leaves it to the status bar while the debugger's wells
  show; as a last resort the row wraps rather than clips. Below it the editor (the only element that grows, with `maxLines` from the pane's rows) runs
  flush to the dock, which holds only open strips (find, go to line, confirm) and a `status` bar whose segments
  appear only when they mean something: the path; the overlay state; `Ln, Col`; the selection
  length; language; indentation; LF/CRLF; Modified. Nothing is ever inserted above or below the editor, so the
  code never moves: every overlay state (attaching, running tests, fetching coverage, no coverage
  yet, not measured, launching, paused elsewhere, failures) is the state badge's text, with details
  in its tooltip, and the status bar's overlay segment; actions sit in the toolbar (Run with
  coverage, `primary` while there is no coverage; Retry after a failed attach). The harness checks
  the first line's text rect before, during and after a coverage run. The gutter is laid out as VS Code and IDEA do: `[sign 2][digits][2] │ [1]`: a two-cell sign
  column (the glyph and a cell of air, so a breakpoint, the paused arrow or a later marker never
  touches the pane edge or the digits and never shifts them), the numbers right-aligned to the
  widest, two cells of air, the hairline, one cell before the code. The hairline is the right border
  of the two air cells (a `muted` run the sheet makes an inline-block exactly one line tall, so the
  border spans the row and rows abut into one continuous line); it sits wherever the digits end,
  with nothing computed from `ch`. Tried and dropped: a `│` glyph (rows overlap or gap at the row
  boundaries), shadows or a padded background on gutter runs (clipped per row or not painted), a
  border with a margin (this renderer drops margins on inline-blocks), and a 1px gradient on the
  scroller placed in `ch` (the scroller has the region's sans face, so the line landed inside the
  digits in other setups). The harness measures, from rects: the gutter is 2 + digits + 2 + 1 cells
  plus the 1px border for 1-, 2-, 3-, 4- and 5-digit files; the hairline is two cells after the
  number's right edge and one cell before the code's column 0 (on a 9-line file and on rows
  1245-1256 of a 1,300-line file); breakpoint and paused signs on lines 1234 and 12345 sit inside the
  sign column; and the hairline column is one colour at every row boundary in the screenshots.
  Numbers are `dim`; the caret line's is the normal ink. The dirty marker is a small `•` in `warning`
  with the tooltip "Unsaved changes". The code sits half a line under the toolbar: the scoped sheet removes the editor field's
  corners and hairline and the regions' 16 px gaps, and replaces the field's padding with half a line
  (`--sf-lh`) on top, outside the scroller, so gutter, code and tints move together (the harness
  checks row 1 sits half a row pitch below the editor's top). The block's line height is about 13%
  over Tern's (`--sf-lh: calc(1em * 1.35)` on this editor, 17.55 px against 15.5 px at 13 px);
  `maxLines` counts lines of that height, so the block divides the rows it has by 1.35 / 1.192 and keeps half a line for the top padding, and
  the harness checks every gutter row sits on its code row. ⌥1 to ⌥4 pick an available overlay. macOS delivers
  Option+digit as the character the layout composes (¡ ™ £ ¢ on a US layout), which the block matches too.
- **Stylesheet.** `plugin/styles/source.css` (the manifest's `styles`) is scoped to
  `[data-surface="plugin.elide.source"]` and colored only with Tern's tokens; it is the design
  guide's sanctioned escape hatch where no prop exists. Tern's stylesheet op rejects what it does not
  know (an unknown property logs `plugin style sheet has errors` and is dropped; `background-attachment`
  did that), so the harness fails on any such log line. The sheet relies only on: custom properties
  (`--elide-tint`, `--sf-lh`), `padding` and its `padding-top`, `padding-right`, `padding-bottom` and
  `padding-left` longhands, `margin`, `gap`, `border`, `border-right`, `border-radius`,
  `background`, `background-color`, `box-shadow` (outer, on blocks and on the tint run), `color`,
  `display: inline-block`, `font-size`, `height`, `vertical-align`, `transition`, an
  `@media (prefers-reduced-motion: reduce)` block, and the values `var()`, `calc()`
  with `em`/`ch`/`px`, `color-mix()` and relative `rgb(from …)`. Not used, because they fail or are
  ignored here: pseudo-elements, positioning on inline runs, margins on inline-blocks, the `lh` unit,
  `background-attachment`. It removes the regions' side padding so the editor runs full-bleed, keeps
  Tern's vertical rhythm on the toolbar and dock fields, and draws the gutter hairline and the line
  tints below. Kit rules load after plugin sheets, so rules that compete with one use doubled
  classes.
- **Line tints, and overlays that move nothing.** Probed in the editor kind: `mark` is the only span
  token that paints a background, untoned; `ins` colors text, `del` strikes it, tone tokens color
  text, and unknown tokens are dropped. Every line
  (in files up to 600 lines; past that only tinted lines) carries one `mark <tone>` run on its first
  character at all times, `mark dim` when no overlay applies, so switching overlays only changes a
  token: no run, sign cell or note slot appears or disappears and no text moves (the harness checks
  the first line's text rect across None, Coverage, Debug and None). The stylesheet gives the run a tint mixed into the page color
  and forced opaque (the glass themes make the page translucent, and translucent copies stripe), 1 px of vertical padding (so adjacent rows meet without a hairline, without changing
  the line's layout) and zero-spread shadows of the same tint every 0.9ch to the right, out to about
  300ch so wide panes have no untinted tail, which overlap so no seams show (only tinted runs carry
  them: transparent copies on every line stalled the window); the scroller clips the band, and later text, the caret and the end-of-line note
  paint over it. Other attempts left visible blocks or did not render: a background on every run
  broke at spaces and token edges; copies every 1ch seamed at fractional pixel edges; a single
  `100vw` shadow showed nothing past the text; and a `::before` band is not positioned against an
  inline run by Tern's renderer: with `top: 0; bottom: 0; left/right: -100vw`, `z-index: -1` and an
  isolated text block, the band covered the whole text block and painted over the text. The harness
  checks the band in the screenshots' pixels: a tinted row differs from an untinted one past its
  text, the neighbouring row stays untinted, and the text stays visible over it. `dim` is transparent. Tints fade over 140 ms (`ease-out`), not under reduced motion.
  Covered lines are `success`, `inferred` lines (closers, blanks and comment-only lines
  that inherit their block's coverage, a state the coverage page is gaining) the success tint at half
  strength, partial `warning`, uncovered `error`, lines changed since the measurement `muted`;
  states the block does not know are treated as unmeasured, a breakpoint line `error` and the paused line a stronger `accent`.
- **Large files.** The block sends the whole text, because the node needs it for offsets, and
  refuses files over 512 KiB (the `tern.fs.read` limit it passes) with an `empty` state that says
  so; unreadable and non-UTF-8 files get the same. Tern's highlighter recolors the whole text on
  every change to the editor node, which measured 0.1 s per keystroke at 300 lines, 0.3 to 0.6 s at
  900, 3.5 s at 2,000 and over 10 s at 5,000. Files over 600 lines are therefore shown without
  `lang` (the status bar says "no highlighting"), which keeps 5,000 lines at about 0.05 to 0.4 s,
  and the caret-line accent (which resends the gutter) stops past 2,000 lines. Upstream item for
  Tern: highlighting incrementally, or not re-highlighting on caret-only
  prop changes, would let the threshold go.
- **Attachment.** With a root the block attaches through the same broker state as the native
  project surfaces (`project_attach`), renews its lease with `project_snapshot` every 30 s, and
  detaches on `pane_exited` or when a background callback finds its pane gone. The binding is not
  saved; a restarted block attaches again.
- **Overlays survive edits.** Each overlay keeps a line map in the buffer (current line to the line
  of the text it was measured against), updated by every edit: lines inserted above shift the
  marks, edited lines keep theirs, deleted lines drop theirs. Breakpoint lines move the same way.
  A coverage tint whose line text differs from the measured text turns `muted`, and
  when the artifact's `sourceDigest` (`sha256-utf16be`: sha256 of the UTF-16BE source, checked with
  `tern.sha256`) does not match the file on disk every tint does and a strip
  says "Coverage measured an older version".
- **Coverage.** The newest snapshot run with `options.coverage` is paged through
  `project_coverage_page` until the file whose path matches, then its lines through `next`. The
  tints sit on the same editor, which stays editable in every overlay; partial lines carry their
  branch count in `virt`. The badge and status bar show the file's percentage. The artifact records
  only covered/uncovered and branch counts (no hit counts), and the JavaScript producer reported no
  branch counts for the harness's ternary, so partial lines have not been seen with real data yet.
  With no coverage run the overlay offers **Run with coverage** (F5; `project_test` on the root with
  `coverage: true`) and follows the project's snapshot through a broker watch until it finishes; F6 refreshes the marks, keeping the
  text the run was anchored to. Tints stay when newer test runs push their run out of the broker's
  last four (the tooltip says so); incomplete coverage reads "N% · incomplete".
- **Debug.** While the Debug overlay is open and attached, with or without a target, the block follows `project_debug_snapshot` (`compact`) through a broker watch
  (`broker.watch`: one `elide-tern-broker watch` child, started with `tern.process.spawn`, that asks every 100 ms and answers when the snapshot changed) and
  re-renders only when the revision, pending flag, controller or error changes; a failed read shows
  "Debugger error" until the next one answers, a command's error until the next stop. The stop is a `▶`
  `accent` sign, its line number in `accent`, the line's `accent` band and a ` paused` note; a
  breakpoint is a `●` `error` sign with its number in `error` and a light `error` band (`○` and `warning` with the adapter's
  message while unverified; `○` muted, "not in the running target", for one set only here while a
  target launched without it runs); where both fall on one line the stop wins. The caret jumps to each new
  stop and F7 returns to it. F9 toggles a breakpoint on the caret line: before a launch it is kept
  locally and passed to `project_debug_launch`; with a live target the file's replacement `lines`
  (mapped back to the launched text) go through `project_debug_request` `breakpoints`. Debug
  controls follow the session: none outside the Debug overlay; a single `primary` Launch (`play`,
  F5) while no target exists; and while a target is launched, running or paused, the Debug
  surface's two wells of icon-only buttons with keycaps: run control (Resume `play` F5, `primary`
  only while it can act; Pause `pause` F6; Stop `stop` ⇧F5, `danger`) and stepping (Step over
  `redo` F10, Step into `arrow-down` F11, Step out `arrow-up` ⇧F11), each with `aria`, a `title`
  naming the action and key, and a `disabled` reason. F6, F7, F10, F11 and ⇧F5 act only while a
  target exists. Test files launch in `test` mode, all with `stop_on_entry` false. Control needs
  `controller == "you"`; the editors of one project in a host share one attachment, so any of them
  controls a target another launched. A stop whose top frame lies in another source file of the
  project opens that file at the stop through `elide://source?…&overlay=debug`, once per stop and
  only when no editor shows it in the Debug overlay already; the launching editor says
  "Paused elsewhere". Every command carries a fresh UUID and is resent with the same UUID and
  payload only when no response arrived.
- **Tern status.** The block reports what it is doing with `cx:status` (Tern 0.9.24), decided by
  `source.block_status` and sent when it changes: `blocked` while it asks a question (a confirm
  strip, such as "changed on disk") or its attachment controls a target paused in this file
  ("Paused at main.mjs:4"), `working` while a target or a coverage run it started runs and while
  the buffer has unsaved changes, then `done` or `error` for how that run ended until the next
  key or click in the block. Tern draws the state on the tab, lists `blocked`, `done` and `error`
  of a pane out of view in its inbox, and asks before closing a `working` or `blocked` pane: the
  only guard a plugin block has against ⌘W discarding unsaved text.
- **Hotness** is hidden. Neither the broker nor
  `elide-project-session` keeps source-located profile samples, so a read-only
  `project_profile_page` op cannot be added from existing data. The missing piece is a profile
  collector in the project session that records samples by `{path, line}` for a run, and a
  `project_profile_page` op paging per-line sample counts like `project_coverage_page`; the block
  would then draw per-line share as `▁▂▃▅▇` gutter glyphs toned `warning`/`error`. Until then the
  Hotness tab is hidden.

`python3 tests/source.py --runtime /path/to/elide [--sdk /path/to/embedder]` opens the block from
an `elide://source` link in an isolated desktop window and drives it by keys: go to line, typing,
save (checked on disk), undo and redo, auto-indent, a reload after an outside write, find, a
coverage run from the block with covered and uncovered marks and their behavior across an unsaved
edit, a breakpoint with F9 and a launch with F5 checked against the broker's own snapshot, a step
into another file opening that file at the stop, a large
file taking edits without highlighting, and an oversized file's empty state. It takes light and
dark screenshots, split beside a terminal and wide in a tab of its own.

### Full-page Tests from the plugin

Bare `elide test` under Tern draws inline; the plugin's **Run tests** (the workspace
toolbar's play button, the project menu and the palette command) opens the full page.
Inside a project that is the shared project surface (`<runtime> tern project …`), which is
always full-screen. Outside one it is `<runtime> test --surface=screen <subject>`, but only
when the runtime takes `--surface`; an older runtime gets no flag.

The window half reads `<runtime> --ignore-version --no-color <command> --help` once per runtime
and command (`test`, `build`, `run`, `install`) and passes `--surface=screen` only when an option line lists
`--surface`; the answer is cached for the window. Runtimes built before the option existed
print no such line and get no flag.

Starting a pane can take longer than 500 ms under the in-process `tern serve` harness, which
`tests/workspace.py` tolerates only for its launch checks (and waits out the 5-second pause
that follows); desktop windows stay within budget.

### Inferred coverage in the broker

`project_coverage_page` serves Task 17's `inferred` state: for a file page it reads the
measured file's current source under the project root and merges
`elide_project_session::coverage::line_states` into the page (see `docs/protocol.md`).
The state passes through unchanged; the source block draws `inferred` at half tint. The
broker does not compare the source with the measured digest (it has no SHA-256), so it
infers only when the file still reaches every measured line; the source block already
dims overlays whose measured identity differs from the open text.

### Compiler diagnostics

`plugin/lib/diagnostics.luau` mirrors the runtime's parser (Elide
`crates/cli/src/building/diagnostics.rs`) on the same samples, copied to
`tests/fixtures/diagnostics/` and checked by `lua tests/diagnostics.lua`: javac (caret
columns, `[lint]` codes, indented notes, closing `Note:` lines), kotlinc plain, with
`[NAME]` codes and Gradle-style `e:`/`w:` with `file://` URLs, and Elide's own
`error: tool: message` / `In file:` / numbered-excerpt form behind `[249ms] ` prefixes. It
de-duplicates and bounds like the runtime (500 kept, exact counts past it), groups by file
(errors first), reads version-1 `diagnostics.json` reports and builds `elide://source`
links. Unlike the runtime it does not canonicalize paths (the lens has no file access to
resolve symlinks), so the lens links what the compiler printed, made absolute.

**Source block overlay.** `elide build` writes
`<root>/.dev/reports/build/tern/run-*/diagnostics.json`. The block lists the run directories when it
opens and on its 2-second disk poll, and checks a directory for its report only when it
first appears and while the report is pending (at most 8 pending at once), not every
directory on every poll. With more than one report, `newest_run` picks the newest: the runtime's
`.dev/reports/build/tern/latest` pointer when it names one of them (validated as
`run-[A-Za-z0-9_-]+` before it becomes part of a path, and a change to it triggers a rescan,
since it is written just after its run's report); else the report with the newest
`finished_ms` (each report read once); else, for runtimes before both, `ls -t` off the
block's thread (a run's directory changes when its report lands). A report's `unfiltered`
count is noted in the badge's tooltip as possible repeats. The **Diagnostics** tab
appears only once a report exists. It keeps this file's diagnostics and draws, per line,
the gutter sign (`●` error, `▲` warning, `•` note), the row band through the same
first-character `mark` run the other overlays use, Tern's dotted `typo` underline on the
token at the reported column, and the message as a `virt` inlay (`+N` when a line has
several). A diagnostic whose line no longer reads as its excerpt (edited since the build, so
possibly fixed) draws nothing until the next build, checked on every edit; undo brings it
back. Lookups go through a line map built once per edit, and reports are read up to 500
diagnostics, as the runtime writes them. The toolbar badge and status segment show "1 error, 2 warnings";
F8 and ⇧F8 step to the next and previous diagnostic. The plan named `n`/`p`, but the block
is an editor where those keys type, so it uses VS Code's keys. Like every overlay, it only
changes tokens: no text moves (`tests/diagnostics_overlay.py` checks the first keyword's
rect). The block now also opens Java files (`*.java`), so javac's diagnostics have a
place to show.

**Build button and status segment.** The workspace toolbar's Build runs
`<runtime> --ignore-version build --surface=screen` when `build --help` lists `--surface`,
else plain `build`. When an `elide build` line typed in a pane finishes, the window half
compares the project's report runs with those present when it started; the one new
report's counts extend the status segment: "Build failed · 3 errors, 1 warning". This is
a directory listing and one bounded read, no process, inside the 50 ms event budget.

### Context-sensitive controls

The window half shows a control only when it can act or has something to show:

- Status segments appear only inside a detected project, and the outcome segment only
  after an `elide test`, `build` or `run` finished in that pane.
- The workspace toolbar follows its editor's file on `focus` and `title` events and, since
  Tern reports no event when an editor opens another document in place or finishes loading
  one, every 250 ms while a toolbar is open (a redraw only when the file changed). **Preview**
  appears only for a Kotlin file. **Debug** stays, because without a debuggable file it
  opens the debugger's target picker; its tooltip says which it will do.
- The project menu lists **View test runs** only once the project has a `run-*` report
  directory under `.dev/reports/tests/tern/`.

Follow-ups this leaves: the menu does not ask the project host for live runs (a run
whose reports were deleted still has history in a running host); Build and Run stay
visible in projects without a JVM or script entry point, which would need the manifest
evaluated; and Files pane and palette commands are not filtered by project yet.

### Why workspaces don't use `cx.layout:tab`

`cx.layout:tab(spec)` builds a tab in one call, but its leaves launch only a shell,
a command or a plugin block. The workspace's editor is a `cx.docs` document and its
toolbar an owner-tagged `cx.canvas` panel; neither is a launch. Building the tab with
`layout:tab` would still need `cx.docs:open` and `cx.canvas:open` afterwards, aimed at
panes the spec created, which is longer than the current sequence of opens and splits
and gives the same result. The workspace keeps the incremental calls.

## Service ownership

- REPL: one session with one persistent polyglot notebook kernel. The shared
  session controller owns language selection, history and meta-commands. The native
  surface preserves drafts and undo state per language. Guest errors preserve
  variables; worker timeout invalidates the session. SDK cancellation currently
  replaces the entire session, losing bindings in all languages.
- LSP/MCP: callers open separate sessions from interactive execution. The broker
  forwards SDK protocol messages and supports named services, polling, and close.
  Actual LSP clients still require Content-Length framing, asynchronous polling,
  cancellation, workspace roots, and capability negotiation. MCP needs its own
  negotiated client transport. A JSON exchange method alone is not an LSP/MCP
  server endpoint.
- Servers with TUI: a separate service class is required. The SDK's persistent
  evaluation kernel is restricted; discovery does not advertise a general
  start/stop/listen/log-stream server lifecycle. Long-running servers must not be
  implemented by disabling the evaluation deadline. Establish the supported
  embedded job/server contract first, then add lifecycle, readiness, log bounds,
  stop/restart, port ownership, and host-side Tern surfaces. Keep that worker
  separate from language tooling and interactive kernels.

The current window launcher refuses remote hosts. Remote launch support needs
host-side discovery of broker binaries, configuration and a compatible SDK; it
must not silently run a remote pane's code locally.

## Shared implementation

The broker links the runtime's `elide-embed-host` crate (the supervised embedding
worker, frame protocol and generated Cap'n Proto bindings, shared with Studio) and
`elide-project-session` from a sibling `../elide` checkout of `elide-dev/runtime`.
No runtime source is vendored, so building the broker needs access to the runtime
repository. `.elide-revision` names the oldest runtime revision the plugin builds
against, and `make check` verifies that `../elide` contains it. SDK archive verification, updates and release packaging belong above
that crate; this repository consumes an explicitly selected, complete SDK directory.

Published Tern contracts: [blocks](https://docs.stencil.so/tern/guides/blocks.html),
[process API](https://docs.stencil.so/tern/reference/api-shared.html),
[plugin SDK](https://github.com/stencil-hq/tern-sdk).
