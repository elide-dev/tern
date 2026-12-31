# Runtime crates

The broker links the runtime crates `elide-embed-host` (supervised embedding worker,
frame protocol and Cap'n Proto bindings) and `elide-project-session` (Apache-2.0)
from a sibling `../elide` checkout of `elide-dev/runtime`. No runtime or Studio
source is vendored. SDK archives/libraries are not vendored either; a selected SDK
directory must retain all of its resources, configuration, compiler workers,
schemas and notices.

## Android helper

`android/elide.ts` is derived from `packages/core` of the `elide-dev/vscode` repository
(MIT, Elide Technologies, Inc.): the Elide distribution, version, build-task, Android SDK
and `adb` helpers, and a reduced project-manifest decoder.

Android frame artwork is decoded with [`@stacksjs/ts-png`](https://github.com/stacksjs/ts-png)
(MIT) and [`@jsquash/webp`](https://github.com/jamsinclair/jSquash) (Apache-2.0), including
the WebAssembly build of libwebp (BSD-3-Clause). `android/LICENSE` carries their notices
and ships beside the helper as `elide-tern-android.LICENSE`.

## Elide mark

`plugin/assets/elide-light.svg` and `elide-dark.svg` are `packages/vscode/media/elide.svg` from
the `elide-dev/vscode` repository (MIT, Elide Technologies, Inc.), with its comment dropped and `currentColor`
replaced by a fixed ink per theme kind. `plugin/styles/icons.css` draws them in place of Tern
icons on Elide-owned elements.

## iOS screen helper

`ios/screen/*.swift` (built as `elide-tern-ios-screen`) is adapted from
[`tddworks/baguette`](https://github.com/tddworks/baguette) at commit
`3340ee2ac7c77cca4423989d17668d22c5447a07` (Apache-2.0): CoreSimulator device lookup,
SimulatorKit framebuffer capture, the Indigo HID touch, button and key recipe, and the
`PurpleWorkspacePort` orientation message. `ios/screen/LICENSE` carries the licence and
ships beside the binary as `elide-tern-ios-screen.LICENSE`.

## iOS simulator frames

Simulator device frames are rendered at run time (`ios/screen/Chrome.swift`, `ios/chrome.ts`) from the
DeviceKit chrome of the user's own Xcode installation (`/Library/Developer/DeviceKit/Chrome`) and cached
per user. Nothing of Apple's artwork is shipped with Tern or stored in this repository.
