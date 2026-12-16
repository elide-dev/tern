-- Unit tests for plugin/lib/devices.luau, the device the next Elide run uses: the devices widget's
-- chip and tooltip, and the devices panel's top line. Run: lua tests/devices.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."
local devices = dofile(here .. "/../plugin/lib/devices.luau")

local failures = 0
local function check(what, got, want)
  if got ~= want then
    failures = failures + 1
    print(string.format("FAIL %s: got %q; want %q", what, tostring(got), tostring(want)))
  end
end

local function avd(name, serial, embeddable)
  if serial then
    return { name = name, serial = serial, state = "running", embeddable = embeddable ~= false }
  end
  return { name = name, state = "stopped" }
end
local function phone(serial, name, state)
  return { serial = serial, name = name, state = state or "device" }
end
local function sim(udid, name, state)
  return { udid = udid, name = name, state = state, runtime = "iOS 26", type = "iPhone" }
end

-- Both platforms listed; `android`/`ios` fields override.
local function data(fields)
  local android = { listed = true, failed = false, avds = {}, devices = {} }
  local ios = { listed = true, failed = false, simulators = {}, devices = {} }
  for k, v in pairs(fields.android or {}) do
    android[k] = v
  end
  for k, v in pairs(fields.ios or {}) do
    ios[k] = v
  end
  return { last = fields.last, android = android, ios = ios }
end

-- The next run's platform, chip text, detail and tone, as one string.
local function next_run(fields)
  local chosen = devices.next(data(fields))
  return chosen.platform .. " | " .. chosen.text .. " | " .. chosen.detail .. " | " .. tostring(chosen.tone)
end

local droid = { platform = "android", name = "droid", serial = "emulator-5556", physical = false, time = 1 }
local pixel = { platform = "android", serial = "R5", physical = true, time = 1 }
local apple = { platform = "ios", udid = "A", name = "Phone A", physical = false, time = 1 }

-- Not listed yet.
check("android listing", next_run({ android = { listed = false } }), "android | Devices | Listing… | muted")
check("listing names the last run's device", next_run({ last = droid, android = { listed = false } }), "android | droid | Listing… | muted")
check("ios listing", next_run({ last = apple, ios = { listed = false } }), "ios | Phone A | Listing… | muted")
-- Failed.
check("android failed", next_run({ last = droid, android = { failed = true, message = "No Android SDK.\nSet one." } }), "android | No device | No Android SDK. | error")
check("ios failed", next_run({ last = apple, ios = { failed = true, message = "No Xcode." } }), "ios | No simulator | No Xcode. | error")
-- Android.
check("one emulator", next_run({ android = { avds = { avd("Other", "emulator-5554"), avd("droid") } } }), "android | Other | Other · running | nil")
check("one phone", next_run({ android = { devices = { phone("R5", "Pixel 8") } } }), "android | Pixel 8 | Pixel 8 · connected | nil")
check("one unnamed phone", next_run({ android = { devices = { phone("R5") } } }), "android | R5 | R5 · connected | nil")
local two = { avds = { avd("Other", "emulator-5554"), avd("droid", "emulator-5556") }, devices = { phone("R5", "Pixel 8"), phone("X", nil, "offline") } }
check("several, last emulator among them", next_run({ last = droid, android = two }), "android | droid | droid · last used of 3 | nil")
check("several, last phone among them", next_run({ last = pixel, android = two }), "android | Pixel 8 | Pixel 8 · last used of 3 | nil")
check("several, no last", next_run({ android = two }), "android | 3 devices | You choose · 3 attached | warn")
local physical_droid = { platform = "android", name = "droid", serial = "emulator-5556", physical = true, time = 1 }
check("a physical last run does not match an AVD", next_run({ last = physical_droid, android = two }), "android | 3 devices | You choose · 3 attached | warn")
check("none, last emulator listed", next_run({ last = droid, android = { avds = { avd("droid") } } }), "android | droid | droid · stopped · last used | muted")
check("none, last emulator gone", next_run({ last = droid, android = { avds = { avd("Other") } } }), "android | No device | The project's emulator | muted")
check("none, last was a phone", next_run({ last = pixel, android = { avds = { avd("droid") } } }), "android | No device | The project's emulator | muted")
-- iOS.
check("one booted", next_run({ last = apple, ios = { simulators = { sim("B", "Phone B", "Booted") } } }), "ios | Phone B | Phone B · booted | nil")
local booted = { sim("A", "Phone A", "Booted"), sim("B", "Phone B", "Booted") }
check("several booted, last among them", next_run({ last = apple, ios = { simulators = booted } }), "ios | Phone A | Phone A · last used of 2 | nil")
local other = { platform = "ios", udid = "Z", name = "Gone", time = 1 }
check("several booted, last not among them", next_run({ last = other, ios = { simulators = booted } }), "ios | 2 simulators | You choose · 2 booted | warn")
check("none booted, last listed", next_run({ last = apple, ios = { simulators = { sim("A", "Phone A", "Shutdown") } } }), "ios | Phone A | Phone A · shutdown · last used | muted")
check("none booted, last gone", next_run({ last = other, ios = { simulators = { sim("A", "Phone A", "Shutdown") } } }), "ios | No simulator | The project's simulator | muted")

-- The platform without a recorded run: Android, unless only its list failed.
check("no last run shows android", devices.next(data({})).platform, "android")
check("android failing shows ios", devices.next(data({ android = { failed = true, message = "No SDK." } })).platform, "ios")
check("both failing shows android", devices.next(data({ android = { failed = true, message = "x" }, ios = { failed = true, message = "y" } })).platform, "android")

-- The card, one string per row: `id label | text | tone | button acts`. `styles/devices.css`
-- picks each button's icon from its row's tone and place, so tones and orders are pinned here.
local function card(fields)
  local lines = {}
  for _, row in ipairs(devices.view(data(fields)).card) do
    local acts = {}
    for _, action in ipairs(row.actions or {}) do
      table.insert(acts, action.id)
    end
    table.insert(lines, row.id .. " " .. tostring(row.label) .. " | " .. row.text .. " | " .. tostring(row.tone) .. " | " .. table.concat(acts, ","))
  end
  return table.concat(lines, "\n")
end

-- The widget: the chip and the platform's mark; the card lists the shown platform first.
local both = {
  last = apple,
  android = {
    avds = { avd("Other", "emulator-5554"), avd("droid"), avd("Studio", "emulator-5558", false) },
    devices = { phone("R5", "Pixel 8"), phone("U1", nil, "unauthorized") },
  },
  ios = { simulators = { sim("A", "Phone A", "Booted"), sim("B", "Phone B", "Shutdown") } },
}
local view = devices.view(data(both))
check("chip", view.text .. " | " .. view.icon .. " | " .. tostring(view.tone), "Phone A | provider-apple-intelligence | nil")
check("card", card(both), table.concat({
  "next Next run | Phone A · booted | nil | ",
  "ios iOS | 2 simulators, 1 booted | nil | ios-create",
  "sim-1 Phone A | booted | ok | ios-show-1,ios-stop-1",
  "sim-2 Phone B | shutdown | muted | ios-start-2",
  "android Android | 3 virtual, 2 running · 1 phone | nil | create",
  "avd-1 Other | running | ok | show-1,stop-1",
  "avd-2 droid | stopped | muted | start-2",
  "avd-3 Studio | running outside Tern | accent | stop-3",
  "phone-1 Pixel 8 | connected | ok | mirror-1",
  "phone-2 U1 | unauthorized | warn | ",
  "tools nil | Device manager | nil | refresh,manager",
}, "\n"))
check("android chip", devices.view(data({ android = { message = "adb is old" } })).icon, "mi-android")
check("a warning, a failure, a list not answered yet", card({ android = { message = "adb is old" }, ios = { listed = false } }), table.concat({
  "next Next run | The project's emulator | muted | ",
  "android Android | adb is old | warn | create",
  "ios iOS | Listing… | muted | ",
  "tools nil | Device manager | nil | refresh,manager",
}, "\n"))
check("a failed list", card({ android = { failed = true, message = "No Android SDK." } }), table.concat({
  "next Next run | The project's simulator | muted | ",
  "ios iOS | 0 simulators | nil | ios-create",
  "android Android | No Android SDK. | error | ",
  "tools nil | Device manager | nil | refresh,manager",
}, "\n"))

-- Tern keeps 32 rows: past them the other platform's devices go first, the tools row stays.
local many = {}
for index = 1, 40 do
  table.insert(many, avd("avd" .. index))
end
local rows = devices.view(data({ last = apple, android = { avds = many }, ios = { simulators = { sim("A", "Phone A", "Booted") } } })).card
check("32 rows", #rows, 32)
check("shown platform kept", rows[4].id, "android")
check("other platform cut", rows[31].id, "avd-27")
check("tools last", rows[32].id, "tools")
rows = devices.view(data({ android = { avds = many } })).card
check("shown platform cut, other header kept", rows[30].id .. " " .. rows[31].id, "avd-28 ios")

-- Long and multi-line text.
local long = string.rep("é", 300)
check("clipped to 160 characters", devices.next(data({ last = droid, android = { failed = true, message = long } })).detail, string.rep("é", 160) .. "…")
check("first line only", devices.next(data({ android = { avds = { avd("line one\nline two", "emulator-5554") } } })).text, "line one")

if failures > 0 then
  print("FAIL " .. failures .. " devices widget case(s)")
  os.exit(1)
end
print("PASS devices widget")
