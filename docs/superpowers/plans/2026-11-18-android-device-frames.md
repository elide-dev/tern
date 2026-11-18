# Android device frames — plan

Status: draft for review, 2026-11-18. Nothing implemented.

## Goal
The device pane (`android/display.ts`, used for emulators via `emulator.ts` and mirrored devices via
`mirror.ts`) draws the screen inside a realistic frame for the detected model, falling back to a stock
frame sized to the screen. A preference picks one of three styles:

| Style     | Draws                                                                       |
|-----------|-----------------------------------------------------------------------------|
| `device`  | Model frame (bezel, corners, cutout); stock frame when the model is unknown. Default. |
| `rounded` | No frame; screen inset by a small pad, corners rounded to the device radius. |
| `raw`     | Today's rectangle, unchanged.                                                |

## Current state (evidence)
- `pump()` (display.ts:332) centres one RGB image (`FRAME_ID`, `f=24`) in `area()`; the device streams
  at the pane's pixel size (`Device.stream(width, height, …)`); touches are fractions of the latest frame.
- Mirror already reads the product name (`productName(lines)`, mirror.ts:130); emulator knows its AVD
  (`advertisements()` gives `directory` = AVD dir, grpc.ts:112).
- Plugin passes argv to `display` (lib/android.luau:622); plugin options live in `plugin/config.json`.

## Design

### 1. Model identity (`android/model.ts`, new)
`identify(device) → { key: string; aliases: string[]; screen: {width, height, densityDpi} }`
- Emulator: AVD `config.ini` → `hw.device.name` (e.g. `pixel_8`), `skin.name`, `skin.path`.
  If `skin.path` resolves to an SDK skin dir (`$SDK/skins/<name>` or system-image `skins/`), use it
  directly: its `layout` file gives the screen rect and `back.webp`/`mask.webp` the art. No network.
- Physical: one `adb shell getprop` batch → `ro.product.device` (codename, primary key),
  `ro.product.model`, `ro.product.manufacturer`; `wm density`.
- `Device` gains `model(): Promise<ModelId>`; both implementations already hold the inputs.

### 2. Frame catalogue (Elide-owned repo)
- New repo `elide-dev/device-frames` (name to confirm): `index.json` keyed by codename with aliases
  (model strings, AVD `hw.device.name`), per entry: image path (PNG, RGBA, portrait), screen rect in
  image pixels, screen corner radius, optional cutout mask, sha256.
- Helper fetches `index.json` from a pinned commit (URL + sha in `android/frames.ts`), then the one
  image needed; cache in `$TERN_PLUGIN_DATA/frames/<sha256>.png`; verify hash. Offline or miss →
  stock frame, no error toast (status line notes "Generic frame: no art for <model>").
- Lookup order: SDK skin (emulator) → catalogue by codename → by alias → stock.
- Assets must be redistributable: start with Android SDK skins (Apache-2.0) and Elide-drawn art;
  no OEM marketing renders without license. **Risk:** coverage of physical devices depends on this.

### 3. Stock frame (`android/frames.ts`)
Procedural, rendered once per size/rotation: black bezel ≈ 4% of short side, outer radius from
screen dp size (phone ≈ 12% of short side, tablet smaller), screen radius from density. Same
output shape as catalogue entries, so rendering has one path.

### 4. Rendering (display.ts)
Layout: fit the whole frame image (not the screen) into `area()`; derive the screen rect in pane
pixels; stream the device at that rect's size. `raw`: frame = screen (today). `rounded`: frame =
screen + pad (≈ 1 cell height / 3).
- Frame art goes **above** the screen as a second kitty image (`SKIN_ID`, `f=32` RGBA, `z=1`) whose
  screen hole is transparent and whose corners/cutout are opaque. This masks the screen's corners
  with zero per-frame work; the RGB frame stream stays `f=24`.
- `rounded`: the overlay is just four corner pieces filled with the terminal background (queried
  once via OSC 11 at start; default black if unanswered).
- Overlay re-sent only on resize/rotation; rotation rotates the portrait art by the frame's rotation
  (emulator `rotation`, mirror's restarted recording).
- Image decode: PNG/WebP via `sharp`-free path — Bun has no built-in decoder; use ffmpeg when present
  (already optional for mirror), else a small PNG decoder (zlib in node). WebP SDK skins need ffmpeg;
  without it fall back to stock. **Decision needed only if this is unacceptable.**
- Input: touches map through the screen rect; clicks on the bezel are ignored (hardware-button
  hotspots out of scope).

### 5. Preference
`android.device_frame = "device" | "rounded" | "raw"` read in lib/android.luau and passed as
`display --frame=<style>`. Open: whether plugins can register typed prefs in Tern's settings tree
(SettingsCx validates against Rust serde types, so likely not) → otherwise `plugin/config.json`
key `device_frame`, documented in README. Changing it restarts open displays (same as reopening).

## Steps
1. `model.ts` + `Device.model()`; unit tests on config.ini/getprop parsing (tests/android-*.test.ts).
2. `frames.ts`: SDK skin `layout` parser, stock generator, catalogue fetch/cache/verify; tests with a
   fixture skin and a fake index.
3. display.ts layout + overlay + `--frame`; manual check in Tern on: Pixel AVD with skin, AVD without
   skin (stock), USB phone with/without catalogue entry, rotation, resize, each style, offline.
4. Seed `elide-dev/device-frames` with SDK skins converted to PNG + index; pin in helper.
5. Preference wiring, README + docs/architecture.md sections.

## Open questions
- Repo name/ownership and asset licensing for physical models.
- Preference location (Tern settings vs plugin config).
- Whether a missing ffmpeg may limit frames to PNG catalogue art.
