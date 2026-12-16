-- The device the next Elide run uses, on the platform of the last run Elide announced, and each
-- device with its buttons: the devices widget's chip and card. Elide chooses as
-- `AndroidLaunch.choose` and `IosSimulators.choose` do: the one attached device (booted simulator),
-- else the project's own when several are; with none, it starts the project's. The plugin does not
-- know the project's device cheaply, so the last run's stands in for it. A pure formatter, kept to
-- the subset Luau shares with Lua 5.4 so `tests/devices.lua` runs under plain `lua`.
--
-- `data`: `{ last?, android, ios }`. `last` is the last run's device, `{ platform = "android" |
-- "ios", name?, serial?, udid?, physical, time }`; `android` is `{ listed, failed, message?, avds,
-- devices }` and `ios` `{ listed, failed, message?, simulators, devices }`, the helpers' `list`
-- arrays as they are; `listed` is whether that list answered yet.

local M = {}

-- A chip or card line longer than this is cut (Tern takes up to 200 characters).
local LIMIT = 160
-- Tern keeps a card's first 32 rows.
local ROWS = 32

-- The card's button labels. `styles/devices.css` draws each as the device manager's icon, chosen
-- by its row's tone and its place in the row, so the tones and button orders below must stay as
-- that sheet lists them. The labels show only if the sheet fails.
local SHOW, STOP, START, CREATE, REFRESH, MANAGER = "Show", "Stop", "Start", "Create", "Refresh", "Device manager"

-- The first line of `text`, at most LIMIT characters.
local function clip(text)
  local line = string.match(text, "^[^\n]*")
  local length = utf8.len(line)
  if not length then
    return string.sub(line, 1, LIMIT)
  end
  if length > LIMIT then
    return string.sub(line, 1, utf8.offset(line, LIMIT + 1) - 1) .. "…"
  end
  return line
end

local function plural(count, one, many)
  if count == 1 then
    return count .. " " .. one
  end
  return count .. " " .. many
end

-- The platform shown: the last run's, else Android unless only its list failed.
local function platform_of(data)
  local last = data.last
  if last and (last.platform == "android" or last.platform == "ios") then
    return last.platform
  end
  if data.android.failed and not data.ios.failed then
    return "ios"
  end
  return "android"
end

-- The next run's Android device: `{ text, detail, tone }`.
local function android_next(android, last)
  local attached = {}
  for _, avd in ipairs(android.avds) do
    if avd.serial then
      table.insert(
        attached,
        { name = avd.name, state = avd.state, last = last and not last.physical and last.name == avd.name }
      )
    end
  end
  for _, device in ipairs(android.devices) do
    if device.state == "device" then
      table.insert(attached, {
        name = device.name or device.serial,
        state = "connected",
        last = last and last.physical and last.serial == device.serial,
      })
    end
  end
  if #attached == 1 then
    local only = attached[1]
    return { text = clip(only.name), detail = clip(only.name .. " · " .. only.state) }
  end
  if #attached > 1 then
    for _, device in ipairs(attached) do
      if device.last then
        return {
          text = clip(device.name),
          detail = clip(device.name .. " · last used of " .. #attached),
        }
      end
    end
    return {
      text = #attached .. " devices",
      detail = "You choose · " .. #attached .. " attached",
      tone = "warn",
    }
  end
  if last and not last.physical then
    for _, avd in ipairs(android.avds) do
      if avd.name == last.name then
        return {
          text = clip(avd.name),
          detail = clip(avd.name .. " · " .. avd.state .. " · last used"),
          tone = "muted",
        }
      end
    end
  end
  return { text = "No device", detail = "The project's emulator", tone = "muted" }
end

-- The next run's iOS simulator: `{ text, detail, tone }`.
local function ios_next(ios, last)
  local booted = {}
  for _, simulator in ipairs(ios.simulators) do
    if simulator.state == "Booted" then
      table.insert(booted, simulator)
    end
  end
  if #booted == 1 then
    return { text = clip(booted[1].name), detail = clip(booted[1].name .. " · booted") }
  end
  if #booted > 1 then
    for _, simulator in ipairs(booted) do
      if last and simulator.udid == last.udid then
        return {
          text = clip(simulator.name),
          detail = clip(simulator.name .. " · last used of " .. #booted),
        }
      end
    end
    return {
      text = #booted .. " simulators",
      detail = "You choose · " .. #booted .. " booted",
      tone = "warn",
    }
  end
  if last then
    for _, simulator in ipairs(ios.simulators) do
      if simulator.udid == last.udid then
        return {
          text = clip(simulator.name),
          detail = clip(simulator.name .. " · " .. string.lower(simulator.state) .. " · last used"),
          tone = "muted",
        }
      end
    end
  end
  return {
    text = "No simulator",
    detail = "The project's simulator",
    tone = "muted",
  }
end

-- What a platform's list holds, in a few words.
local function summary(data, platform)
  local section = data[platform]
  if not section.listed then
    return "Listing…"
  end
  if section.failed or section.message then
    return clip(section.message)
  end
  if platform == "ios" then
    local booted = 0
    for _, simulator in ipairs(section.simulators) do
      if simulator.state == "Booted" then
        booted = booted + 1
      end
    end
    local text = plural(#section.simulators, "simulator", "simulators")
    if booted > 0 then
      text = text .. ", " .. booted .. " booted"
    end
    return text
  end
  local running, phones = 0, 0
  for _, avd in ipairs(section.avds) do
    if avd.serial then
      running = running + 1
    end
  end
  for _, device in ipairs(section.devices) do
    if device.state == "device" then
      phones = phones + 1
    end
  end
  local text = #section.avds .. " virtual"
  if running > 0 then
    text = text .. ", " .. running .. " running"
  end
  if phones > 0 then
    text = text .. " · " .. plural(phones, "phone", "phones")
  end
  return text
end

-- The next run's device: `{ platform, text, detail, tone? }`, `text` its name in a few words and
-- `detail` the line that says why, or what keeps the plugin from knowing it.
function M.next(data)
  local platform = platform_of(data)
  local section = data[platform]
  local last = data.last
  if last and last.platform ~= platform then
    last = nil
  end
  local chosen
  if not section.listed then
    chosen = { text = (last and last.name) and clip(last.name) or "Devices", detail = "Listing…", tone = "muted" }
  elseif section.failed then
    chosen = {
      text = platform == "android" and "No device" or "No simulator",
      detail = clip(section.message),
      tone = "error",
    }
  elseif platform == "android" then
    chosen = android_next(section, last)
  else
    chosen = ios_next(section, last)
  end
  chosen.platform = platform
  return chosen
end

-- The icon of a platform's devices, as the device manager's rows draw it.
function M.icon(platform)
  if platform == "ios" then
    return "provider-apple-intelligence"
  end
  return "mi-android"
end

local function button(id, label)
  return { id = id, label = label }
end

-- A platform's card rows: a header with its count and create button, then a row per device with
-- its state and buttons, whose ids are the device manager's acts.
local function rows_of(data, platform)
  local section = data[platform]
  local header = { id = platform, label = platform == "ios" and "iOS" or "Android", text = summary(data, platform) }
  if not section.listed then
    header.tone = "muted"
    return { header }
  end
  if section.failed then
    header.tone = "error"
    return { header }
  end
  -- No tone: the sheet draws a toneless row's one button as create.
  header.tone = section.message and "warn" or nil
  header.actions = { button(platform == "ios" and "ios-create" or "create", CREATE) }
  local rows = { header }
  if platform == "ios" then
    for index, simulator in ipairs(section.simulators) do
      local booted = simulator.state == "Booted"
      table.insert(rows, {
        id = "sim-" .. index,
        label = clip(simulator.name),
        text = string.lower(simulator.state),
        tone = booted and "ok" or "muted",
        actions = booted and { button("ios-show-" .. index, SHOW), button("ios-stop-" .. index, STOP) }
          or { button("ios-start-" .. index, START) },
      })
    end
    return rows
  end
  for index, avd in ipairs(section.avds) do
    local row = { id = "avd-" .. index, label = clip(avd.name) }
    if avd.serial and avd.embeddable == false then
      -- An emulator started outside Tern cannot be shown; the manager says why.
      row.text, row.tone = "running outside Tern", "accent"
      row.actions = { button("stop-" .. index, STOP) }
    elseif avd.serial then
      row.text, row.tone = "running", "ok"
      row.actions = { button("show-" .. index, SHOW), button("stop-" .. index, STOP) }
    else
      row.text, row.tone = "stopped", "muted"
      row.actions = { button("start-" .. index, START) }
    end
    table.insert(rows, row)
  end
  for index, device in ipairs(section.devices) do
    local connected = device.state == "device"
    table.insert(rows, {
      id = "phone-" .. index,
      label = clip(device.name or device.serial),
      text = connected and "connected" or device.state,
      tone = connected and "ok" or "warn",
      actions = connected and { button("mirror-" .. index, SHOW) } or nil,
    })
  end
  return rows
end

-- The widget's view: the next run's device on the chip; its card has the next run, then each
-- platform's devices with their buttons, the shown platform first, then refresh and the manager.
function M.view(data)
  local chosen = M.next(data)
  local other = chosen.platform == "android" and "ios" or "android"
  local first, second = rows_of(data, chosen.platform), rows_of(data, other)
  local card = { { id = "next", label = "Next run", text = chosen.detail, tone = chosen.tone } }
  -- Past the row limit, the other platform's devices go first, then the shown one's.
  local room = ROWS - 1
  for _, row in ipairs(first) do
    if #card < room - math.min(#second, 1) then
      table.insert(card, row)
    end
  end
  for _, row in ipairs(second) do
    if #card < room then
      table.insert(card, row)
    end
  end
  table.insert(card, {
    id = "tools",
    text = "Device manager",
    actions = { button("refresh", REFRESH), button("manager", MANAGER) },
  })
  return { text = chosen.text, icon = M.icon(chosen.platform), tone = chosen.tone, card = card }
end

return M
