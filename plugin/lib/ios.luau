-- iOS simulators in the device manager and the palette, through the `elide-tern-ios` helper.
-- `android.luau` owns the manager canvas and the device panes; it hands its helpers over in
-- `M.install` and appends `M.section` to its view.
local settings = require("./config")
local ui = tern.ui
local M = {}
local configuration
local hooks

local HELPER_MISSING = "Could not run the iOS helper; run make ios."

local function helper()
  return settings.helper(configuration() or {}, "ios")
end

-- The manager's iOS half; a palette command passes a fresh `state`.
local function section_state(state)
  state.ios = state.ios or { simulators = {}, devices = {} }
  return state.ios
end

-- Runs the helper's `command --json`; `done(current, value)` gets its result. A failure toasts the
-- helper's error, or calls `failed(current, message)` when given. With `state`, the manager shows
-- itself busy meanwhile and ignores the request while another runs.
local function call(cx, state, command, arguments, done, failed)
  local ios = state and section_state(state)
  if ios and ios.busy then
    return
  end
  local function finish(current)
    if ios then
      ios.busy = false
      if current and hooks.alive(current, state) then
        hooks.render(current, state)
      end
    end
  end
  local function fail(current, message)
    finish(current)
    if not current then
      return
    end
    if failed then
      failed(current, message)
    else
      current:toast("error", message)
    end
  end
  local argv = { helper(), command, "--json" }
  for _, argument in arguments do
    table.insert(argv, argument)
  end
  if ios then
    ios.busy = true
    hooks.render(cx, state)
  end
  local ok = pcall(tern.process.run, argv, { timeout_ms = 600000 }, function(result, current)
    local decoded, value = pcall(tern.json.decode, result.stdout or "")
    if result.status ~= 0 or not decoded or type(value) ~= "table" then
      local message = decoded and type(value) == "table" and value.error
      fail(current, tostring(message or (result.stderr ~= "" and result.stderr) or HELPER_MISSING))
      return
    end
    finish(current)
    if current then
      done(current, value)
    end
  end)
  if not ok then
    fail(cx, HELPER_MISSING)
  end
end

-- The device pane's title, as `SimulatorDevice.title` (ios/simulator.ts) sets it.
function M.title(device)
  return device.name .. " · " .. string.sub(device.udid, 1, 8)
end

function M.argv(device, frame)
  local argv = { helper(), "display", "--frame", frame, "--udid", device.udid, "--name", device.name }
  if device.start then
    table.insert(argv, "--start")
  end
  return argv
end

-- Lists the simulators and paired devices into `state.ios`, independent of the Android list, so a
-- machine without an Android SDK still shows them. A newer refresh supersedes one in flight. A
-- `quiet` one (the widget's background list) leaves `busy` to the actions clicked meanwhile.
function M.refresh(cx, state, quiet)
  local ios = section_state(state)
  ios.generation = (ios.generation or 0) + 1
  local generation = ios.generation
  if not quiet then
    ios.busy = true
  end
  local function settle(current, value, message, failed)
    if ios.generation ~= generation then
      return
    end
    ios.simulators, ios.devices, ios.message, ios.failed, ios.listed =
      value.simulators or {}, value.devices or {}, message, failed, true
    if not quiet then
      ios.busy = false
    end
    if current and hooks.alive(current, state) then
      hooks.render(current, state)
    end
  end
  local ok = pcall(tern.process.run, { helper(), "list", "--json" }, { timeout_ms = 60000 }, function(result, current)
    local decoded, value = pcall(tern.json.decode, result.stdout or "")
    if result.status ~= 0 or not decoded or type(value) ~= "table" then
      local message = decoded and type(value) == "table" and value.error
      settle(current, {}, tostring(message or (result.stderr ~= "" and result.stderr) or HELPER_MISSING), true)
      return
    end
    local warnings = value.warnings and #value.warnings > 0 and table.concat(value.warnings, "\n") or nil
    settle(current, value, warnings, false)
  end)
  if not ok then
    settle(cx, {}, HELPER_MISSING, true)
  end
end

-- Refreshes the iOS half of every open manager.
local function refresh_all(cx)
  hooks.touch()
  for _, entry in hooks.entries do
    if entry.pane then
      M.refresh(cx, entry)
    end
  end
end

-- What a paired device's state means here: it is listed, never shown.
local DEVICE_STATES = {
  connected = "connected",
  disconnected = "not connected",
  unpaired = "not paired · trust this Mac on the device",
}

function M.section(state, disabled)
  local ios = state.ios or { simulators = {}, devices = {}, busy = true }
  local off = disabled or ios.busy
  local nodes = {
    ui.node("row", { role = "android-toolbar", gap = "xs" }, {
      ui.node("col", { grow = 1 }, { ui.el("strong", { role = "android-heading", text = "iOS devices" }) }),
      hooks.button("plus", "Create iOS simulator…", "ios-create", off or ios.failed),
    }),
  }
  if ios.message then
    table.insert(nodes, ui.el("div", { role = "android-status", text = ios.message }))
  end
  local rows = {}
  for index, simulator in ios.simulators do
    local actions = {}
    if simulator.state == "Booted" then
      actions = {
        hooks.button("eye", "Show", "ios-show-" .. index, off),
        hooks.button("stop", "Stop", "ios-stop-" .. index, off),
      }
    elseif simulator.state == "Shutdown" then
      actions = {
        hooks.button("play", "Start", "ios-start-" .. index, off),
        hooks.button("trash", "Delete…", "ios-delete-" .. index, off),
      }
    end
    local detail = string.lower(simulator.state) .. " · " .. simulator.runtime .. " · " .. simulator.type
    -- The Apple mark tells simulators from paired devices, as Android's mark does AVDs.
    table.insert(
      rows,
      hooks.device_row(
        "provider-apple-intelligence",
        "iOS simulator",
        simulator.name,
        detail,
        simulator.state == "Booted",
        actions
      )
    )
  end
  for _, device in ios.devices or {} do
    local detail = DEVICE_STATES[device.state] or device.state
    if device.os then
      detail ..= " · iOS " .. device.os
    end
    if device.model then
      detail ..= " · " .. device.model
    end
    table.insert(
      rows,
      hooks.device_row("smartphone", "Physical device", device.name, detail, device.state == "connected", {})
    )
  end
  if #rows > 0 then
    table.insert(nodes, ui.node("col", { gap = "sm" }, rows))
  elseif not ios.message and not ios.busy then
    table.insert(nodes, ui.el("div", { role = "android-summary", text = "No iOS simulators." }))
  end
  if #(ios.devices or {}) > 0 then
    table.insert(
      nodes,
      ui.el("div", {
        role = "android-summary",
        text = "Elide runs iOS apps on simulators; paired iPhones and iPads are listed only.",
      })
    )
  end
  return nodes
end

local function show(cx, simulator, start, replace)
  hooks.show(cx, { ios = true, udid = simulator.udid, name = simulator.name, start = start }, replace)
end

local function stop(cx, state, simulator)
  call(cx, state, "stop", { "--udid", simulator.udid }, function(current, value)
    current:toast("info", value.message or ("Stopped " .. simulator.name .. "."))
    refresh_all(current)
  end)
end

local function delete(cx, state, simulator)
  cx:pick({
    placeholder = "Delete " .. simulator.name .. " and all its data?",
    items = {
      { label = "Cancel", value = "cancel" },
      { label = "Delete " .. simulator.name, value = "delete" },
    },
  }):next(function(item, err, current)
    if current and item and item.value == "delete" then
      call(current, state, "delete", { "--udid", simulator.udid, "--yes" }, function(done, value)
        done:toast("info", value.message or ("Deleted " .. simulator.name .. "."))
        refresh_all(done)
      end)
    elseif current and err then
      current:toast("error", err)
    end
  end)
end

-- Asks for a runtime, a device type and a name, then creates the simulator.
local function create(cx, state)
  call(cx, state, "runtimes", {}, function(current, value)
    local runtimes = value.runtimes or {}
    if #runtimes == 0 then
      current:toast(
        "info",
        "No iOS simulator runtime is installed.",
        "Install one with: xcodebuild -downloadPlatform iOS"
      )
      return
    end
    local items = {}
    for index, runtime in runtimes do
      table.insert(items, { label = runtime.name, detail = runtime.identifier, value = tostring(index) })
    end
    current:pick({ placeholder = "iOS runtime", icon = "smartphone", items = items }):next(function(picked, err, fresh)
      local runtime = picked and runtimes[tonumber(picked.value)]
      if err and fresh then
        fresh:toast("error", err)
      end
      if not runtime or not fresh then
        return
      end
      local types = {}
      for index, kind in runtime.types or {} do
        table.insert(types, { label = kind.name, value = tostring(index) })
      end
      fresh
        :pick({ placeholder = "Device type", icon = "smartphone", items = types })
        :next(function(chosen, type_err, next_cx)
          local kind = chosen and runtime.types[tonumber(chosen.value)]
          if type_err and next_cx then
            next_cx:toast("error", type_err)
          end
          if not kind or not next_cx then
            return
          end
          next_cx
            :prompt({ placeholder = "Simulator name", value = kind.name, action = "create" })
            :next(function(name, name_err, final)
              if name_err and final then
                final:toast("error", name_err)
              elseif final and name and name ~= "" then
                local arguments = { "--name", name, "--type", kind.identifier, "--runtime", runtime.identifier }
                call(final, state, "create", arguments, function(done, result)
                  done:toast("info", result.message or ("Created " .. name .. "."))
                  refresh_all(done)
                end)
              end
            end)
        end)
    end)
  end)
end

function M.action(cx, state, act)
  local ios = section_state(state)
  if ios.busy then
    return
  end
  if act == "ios-create" then
    create(cx, state)
    return
  end
  local command, index = string.match(act, "^ios%-(%a+)%-(%d+)$")
  local simulator = index and ios.simulators[tonumber(index)]
  if not simulator then
    return
  end
  if command == "start" then
    show(cx, simulator, true, state.pane)
  elseif command == "show" then
    show(cx, simulator, false, state.pane)
  elseif command == "stop" then
    stop(cx, state, simulator)
  elseif command == "delete" then
    delete(cx, state, simulator)
  end
end

-- Asks whether to stop the simulator whose pane closed, unless it is not running.
function M.closed(cx, display)
  call(cx, nil, "list", {}, function(current, value)
    local running
    for _, simulator in value.simulators or {} do
      if simulator.udid == display.udid and simulator.state == "Booted" then
        running = simulator
      end
    end
    if not running then
      return
    end
    hooks.offer_close(
      current,
      "Simulator " .. running.name,
      "Stop simulator " .. running.name,
      "Keep the simulator running",
      function(fresh)
        stop(fresh, nil, running)
      end
    )
  end, function() end)
end

-- Elide runs an iOS application on the one booted simulator, whatever runs there, so a Run
-- names its simulator when a simulator another tab's device pane shows (`hooks.held`) is booted:
-- the one other booted simulator (`--device`), a choice between several, or else the project's
-- own (`--simulator`). Calls `done(cx, args)` once with the arguments for `elide run`, empty when
-- nothing needs naming, or false when the user cancelled. `app` is the application chosen to run
-- in `root`, nil when there was no choice; a project that names no iOS keeps Elide's choice.
function M.run_device(cx, root, app, done)
  -- The Run opens in the tab on screen.
  local tab = hooks.screen_tab(cx)
  local elsewhere = false
  for _, display in hooks.held(cx, tab) do
    elsewhere = elsewhere or display.ios
  end
  local named = app and app.platform == "ios"
  if not app then
    local read, manifest = pcall(tern.fs.read, root .. "/elide.pkl", 1048576)
    named = read and string.find(string.lower(manifest), "ios", 1, true) ~= nil
  end
  if not elsewhere or not named then
    done(cx, {})
    return
  end
  call(cx, nil, "list", {}, function(current, value)
    local taken = hooks.held(current, tab)
    local free, busy = {}, false
    for _, simulator in value.simulators or {} do
      if simulator.state == "Booted" then
        if taken["ios:" .. simulator.udid] then
          busy = true
        else
          table.insert(free, simulator)
        end
      end
    end
    if not busy then
      done(current, {})
    elseif #free == 0 then
      done(current, { "--simulator" })
    elseif #free == 1 then
      done(current, { "--device=" .. free[1].udid })
    else
      local items = {}
      for _, simulator in free do
        table.insert(
          items,
          { label = simulator.name, detail = simulator.runtime, value = "--device=" .. simulator.udid }
        )
      end
      table.insert(items, { label = "The project's simulator", value = "--simulator" })
      current
        :pick({ placeholder = "Run on which simulator?", icon = "smartphone", action = "run", items = items })
        :next(function(item, err, fresh)
          if not fresh then
            return
          end
          if item then
            done(fresh, { item.value })
            return
          end
          if err then
            fresh:toast("error", err)
          end
          done(fresh, false)
        end)
    end
  end, function(current)
    -- Without the list, Elide chooses as it would outside Tern.
    done(current, {})
  end)
end

-- Elide writes one marker per simulator it selects for a run in a Tern pane
-- (ELIDE_IOS_SIMULATOR_ANNOUNCE, set by the spawn hook): `{ udid, name, pane, time }`.
local STARTED = tern.plugin.data .. "/ios/started"
local STARTED_SECONDS = 120

-- Claims the markers naming a pane of this window, each second, and shows the simulator of the
-- newest one in the place of the open simulator pane, if any: runs share one simulator pane, which
-- follows the last run's simulator. Older markers claimed with it are dropped, not each opened. A
-- marker for a simulator `simctl` does not list as booted (one a test made up, or one shut down
-- or deleted since) opens nothing.
function M.watch_started(cx)
  if cx.hosts:current().kind == "local" and tern.fs.exists(STARTED) then
    local newest
    for _, file in tern.fs.list(STARTED) do
      local path = STARTED .. "/" .. file
      if string.sub(file, -5) == ".json" then
        local ok, marker = pcall(function()
          return tern.json.decode(tern.fs.read(path, 4096))
        end)
        local valid = ok
          and type(marker) == "table"
          and type(marker.udid) == "string"
          and type(marker.name) == "string"
          and type(marker.pane) == "number"
          and type(marker.time) == "number"
        if not valid or os.time() - marker.time > STARTED_SECONDS then
          pcall(tern.fs.remove, path)
        elseif cx.session:pane(marker.pane) then
          pcall(tern.fs.remove, path)
          if not newest or marker.time >= newest.time then
            newest = marker
          end
        end
      end
    end
    if newest then
      call(cx, nil, "list", {}, function(current, value)
        for _, simulator in value.simulators or {} do
          if simulator.udid == newest.udid and simulator.state == "Booted" then
            local device = { ios = true, udid = newest.udid, name = newest.name }
            hooks.ran(device, newest.time)
            hooks.show(current, device, hooks.simulator_pane(current, newest.pane), nil, newest.pane, true)
            return
          end
        end
      end, function(current, message)
        current:toast("error", "Could not show " .. newest.name .. ": " .. tostring(message))
      end)
    end
  end
  tern.timer(1000, function(current)
    if current then
      M.watch_started(current)
    end
  end)
end

function M.install(config, installed)
  configuration, hooks = config, installed
  for _, spec in
    {
      { id = "create", title = "Create iOS simulator" },
      { id = "start", title = "Start iOS simulator", wants = "Shutdown" },
      { id = "show", title = "Show iOS simulator", wants = "Booted" },
      { id = "stop", title = "Stop iOS simulator", wants = "Booted" },
      { id = "delete", title = "Delete iOS simulator", wants = "Shutdown" },
    }
  do
    tern.command({
      id = "ios_" .. spec.id,
      title = spec.title,
      icon = "smartphone",
      run = function(cx)
        if not hooks.local_host(cx) then
          return
        end
        if spec.id == "create" then
          create(cx, nil)
          return
        end
        call(cx, nil, "list", {}, function(current, value)
          local items, matching = {}, {}
          for _, simulator in value.simulators or {} do
            if simulator.state == spec.wants then
              matching[simulator.udid] = simulator
              table.insert(items, { label = simulator.name .. " · " .. simulator.runtime, value = simulator.udid })
            end
          end
          if #items == 0 then
            current:toast("info", "No matching simulators. Open the device manager to refresh or create one.")
            return
          end
          current:pick({ placeholder = spec.title, items = items }):next(function(item, err, fresh)
            local simulator = item and matching[item.value]
            if err and fresh then
              fresh:toast("error", err)
            elseif simulator and fresh then
              if spec.id == "start" or spec.id == "show" then
                show(fresh, simulator, spec.id == "start")
              elseif spec.id == "stop" then
                stop(fresh, nil, simulator)
              else
                delete(fresh, nil, simulator)
              end
            end
          end)
        end)
      end,
    })
  end
end

return M
