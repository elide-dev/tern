-- Unit tests for plugin/lib/apps.luau, the applications a keyed `elide build --inspect` listing
-- registers. Run: lua tests/apps.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."
local apps = dofile(here .. "/../plugin/lib/apps.luau")

local failures = 0
local function names(list)
  local out = {}
  for _, app in ipairs(list) do
    table.insert(out, (app.project and (app.project .. ":") or "") .. app.artifact .. "@" .. app.platform)
  end
  return table.concat(out, " ")
end
local function check(what, got, want)
  if got ~= want then
    failures = failures + 1
    print(string.format("FAIL %s: got %q; want %q", what, got, want))
  end
end

-- A project of its own: plain keys, each application also registered per kind of device.
local android = [[
49 tasks available:

  maven-dependencies   Resolve and download Maven dependencies
    display: Resolving main JVM dependencies
    --fresh   Re-download dependencies even if present in the local cache

  android-emulator   Boot the Android emulator
    --window (or --no-window)   Show the emulator window

  android-run-device-shop   Install and launch 'shop' on a connected device
    --device=<value>   Serial number of the device to install on

  android-run-device-staff   Install and launch 'staff' on a connected device

  android-run-emulator-shop   Install and launch 'shop' on the emulator

  android-run-emulator-staff   Install and launch 'staff' on the emulator

  android-run-shop   Install and launch 'shop' on a device
    --device=<value>   Serial number of the device to install on
    --follow (or --no-follow) [default: true]   Follow the application's log until it exits

  android-run-staff   Install and launch 'staff' on a device

Global options:
    --list   List the recipes available to this project
]]
check("android apps", names(apps.parse(android)), "shop@android staff@android")
check("android apps are the project's own", names(apps.own(apps.parse(android), nil)), "shop@android staff@android")

local ios = [[
38 tasks available:

  ios-run-app   Install and run 'app' on a booted simulator, else the project's simulator
    --device=<value>   Serial number of the device to install on

  ios-run-simulator-app   Install and run 'app' on the project's simulator

  ios-run-simulator-staff   Install and run 'staff' on the project's simulator

  ios-run-staff   Install and run 'staff' on a booted simulator, else the project's simulator

  ios-simulator   Boot the project's simulator
]]
check("ios apps", names(apps.parse(ios)), "app@ios staff@ios")

-- An application may be named like a device kind: only a key whose remainder is itself an
-- application is that application's variant.
local named = [[
4 tasks available:

  android-run-emulator-lab   Install and launch 'emulator-lab' on a device
  android-run-device-emulator-lab   Install and launch 'emulator-lab' on a connected device
  android-run-emulator-emulator-lab   Install and launch 'emulator-lab' on the emulator
  ios-run-simulator   Install and run 'simulator' on a booted simulator
]]
check("names like device kinds", names(apps.parse(named)), "emulator-lab@android simulator@ios")

-- One project building for both platforms.
local both = [[
6 tasks available:

  android-run-shop   Install and launch 'shop' on a device
  android-run-device-shop   Install and launch 'shop' on a connected device
  android-run-emulator-shop   Install and launch 'shop' on the emulator
  ios-run-shop-ios   Install and run 'shop-ios' on a booted simulator, else the project's simulator
  ios-run-simulator-shop-ios   Install and run 'shop-ios' on the project's simulator
]]
check("both platforms", names(apps.parse(both)), "shop@android shop-ios@ios")

-- A workspace lists every member's targets under the member's name, from any of its directories.
local workspace = [[
62 tasks across 3 projects:

shop-workspace
  shop-workspace:maven-dependencies   Resolve and download Maven dependencies
    display: [shop-workspace] Resolving main JVM dependencies

phone
  phone:ios-run-app   Install and run 'app' on a booted simulator, else the project's simulator
    --device=<value>   Serial number of the device to install on
  phone:ios-run-simulator-app   Install and run 'app' on the project's simulator
  phone:ios-run-staff   Install and run 'staff' on a booted simulator, else the project's simulator
  phone:ios-run-simulator-staff   Install and run 'staff' on the project's simulator

tablet
  tablet:ios-run-app   Install and run 'app' on a booted simulator, else the project's simulator
  tablet:ios-run-simulator-app   Install and run 'app' on the project's simulator

Global options:
    --list   List the recipes available to this project
]]
local listed = apps.parse(workspace)
check("workspace apps", names(listed), "phone:app@ios phone:staff@ios tablet:app@ios")
local member = { name = "phone", workspace = { name = "shop-workspace", root = "/w" } }
check("a member chooses among its own", names(apps.own(listed, member)), "phone:app@ios phone:staff@ios")
check("another member's are not offered", names(apps.own(listed, { name = "tablet", workspace = {} })), "tablet:app@ios")
-- Elide chooses the project first at a workspace root, and an unreadable document offers nothing.
check("workspace root", names(apps.own(listed, { name = "shop-workspace", members = {} })), "")
check("no project document", names(apps.own(listed, nil)), "")

-- A test APK is set aside when the project has an application its tests run against, as Elide
-- does: `elide run` there starts the application without asking.
local tested = [[
9 tasks available:

  android-run-app   Install and launch 'app' on a device
  android-run-device-app   Install and launch 'app' on a connected device
  android-run-emulator-app   Install and launch 'app' on the emulator
  android-run-tests   Install and launch 'tests' on a device
  android-run-device-tests   Install and launch 'tests' on a connected device
  android-run-emulator-tests   Install and launch 'tests' on the emulator
  android-test-tests   Run the instrumented tests of 'tests' on a device
  ios-run-phone   Install and run 'phone' on a booted simulator, else the project's simulator
]]
check("a declared test APK is set aside", names(apps.own(apps.parse(tested), nil)), "app@android phone@ios")
-- An application tested by its own `src/androidTest` has a test target too, beside the test
-- APK's: it stays an application.
local implicit = [[
7 tasks available:

  android-run-app   Install and launch 'app' on a device
  android-run-device-app   Install and launch 'app' on a connected device
  android-run-emulator-app   Install and launch 'app' on the emulator
  android-run-kiosk   Install and launch 'kiosk' on a device
  android-test-app   Run the instrumented tests of 'app' on a device
  app-androidTest
]]
check("an application with androidTest sources", names(apps.own(apps.parse(implicit), nil)), "app@android kiosk@android")
-- Only test APKs: Elide chooses between them, so they are offered.
local only = [[
4 tasks available:

  android-run-unit   Install and launch 'unit' on a device
  android-test-unit   Run the instrumented tests of 'unit' on a device
  android-run-flows   Install and launch 'flows' on a device
  android-test-flows   Run the instrumented tests of 'flows' on a device
]]
check("only test APKs", names(apps.own(apps.parse(only), nil)), "unit@android flows@android")

check("no applications", names(apps.parse("3 tasks available:\n\n  jar   Package the jar\n  android-avd   Create the device\n")), "")
check("empty listing", names(apps.parse("")), "")

if failures > 0 then
  print("FAIL " .. failures .. " application listing case(s)")
  os.exit(1)
end
print("PASS application listing")
