local apps = require("./apps")
local devices = require("./devices")
local ios = require("./ios")
local settings = require("./config")
local ui = tern.ui
local M = {}
local entries = {}
-- Device panes by serial: `{pane, name, physical}`, kept in kv so a plugin reload still knows them.
-- Each window keeps its own (pane ids are per window): `DISPLAYS .. ":" .. window key`.
local displays = {}
local DISPLAYS = "android:displays"
local configuration, plugin_path, runtime_path
local refresh
-- The device view's frame style, shared by every window; `display --frame` takes `value`.
local FRAME = "android:frame"
local FRAMES = {
  { value = "device", label = "Device frame", detail = "The device's own frame, or a generic one" },
  { value = "rounded", label = "Rounded corners", detail = "No frame; the screen inset, with rounded corners" },
  { value = "raw", label = "Screen only", detail = "The plain rectangular screen" },
}

-- The device of the last run Elide announced, shared by every window: `{ platform, name?, serial?,
-- udid?, physical, time }` (`time` in unix seconds, the marker's).
local LAST = "devices:last-run"
-- The devices widget's state: a manager without a pane, so the manager's actions run on it as
-- they are. It lists on its own (`poll`) while the widget is in the bar.
local widget = { widget = true }

-- Lists again at the widget's next tick: devices may have changed.
local function touch()
  widget.polled = nil
end

local function frame_style()
  local chosen = tern.kv.get(FRAME)
  for _, style in FRAMES do
    if style.value == chosen then
      return style
    end
  end
  return FRAMES[1]
end

local function key(cx, pane)
  return "android:" .. cx:window_key() .. ":" .. tostring(pane)
end

local function alive(cx, state)
  return not state.closed and (not state.pane or cx.session:pane(state.pane) ~= nil)
end

-- A quiet icon-only button, as in Tern's own toolbars; `title` is its tooltip and accessible name.
local function button(icon, title, action, disabled, busy)
  return ui.button("", {
    icon = icon,
    title = title,
    variant = "quiet",
    role = "android-" .. action,
    disabled = disabled,
    busy = busy,
    actions = { click = action },
  })
end

-- One device row: kind icon, name and state, actions.
local function device_row(icon, kind, name, detail, running, actions)
  return ui.node("row", { role = "android-device", gap = "md" }, {
    ui.node("icon", { role = "android-device-kind", name = icon, title = kind, aria = { label = kind } }),
    ui.node("col", { role = "android-device-info", gap = "sm", grow = 1 }, {
      ui.el("strong", { text = name, role = "android-device-name" }),
      ui.el("div", { role = running and "android-running" or "android-stopped", text = detail }),
    }),
    ui.node("row", { role = "android-device-actions", gap = "xs" }, actions),
  })
end

-- What an attached device's adb state means for mirroring it.
local DEVICE_STATES = {
  device = "connected",
  unauthorized = "unauthorized · allow USB debugging on the device",
  offline = "offline · reconnect it",
}

-- The QR code as rows of run-length `div`s (one per run of equal modules, sized by `data-w`),
-- far below the canvas node cap; `tern.css` draws them black on white.
local function qr_node(rows)
  local lines = {}
  for _, row in rows do
    local runs = {}
    local at = 1
    while at <= #row do
      local ink = string.sub(row, at, at)
      local finish = at
      while finish < #row and string.sub(row, finish + 1, finish + 1) == ink do
        finish += 1
      end
      table.insert(
        runs,
        ui.el("div", {
          role = ink == "1" and "android-qr-ink" or "android-qr-gap",
          attrs = { ["data-w"] = tostring(finish - at + 1) },
        })
      )
      at = finish + 1
    end
    table.insert(lines, ui.el("div", { role = "android-qr-row" }, runs))
  end
  return ui.el("div", { role = "android-qr", attrs = { ["aria-label"] = "Wi-Fi pairing QR code" } }, lines)
end

-- The Wi-Fi pairing view: a QR code to scan, and the devices showing a pairing code.
local function render_pairing(cx, state)
  local pairing = state.pairing
  local view = {
    ui.node("row", { role = "android-toolbar", gap = "xs" }, {
      button("back", "Back to devices", "pair-back", state.busy),
      ui.node("col", { grow = 1 }, { ui.el("strong", { role = "android-heading", text = "Pair device over Wi-Fi" }) }),
    }),
    ui.el("div", {
      role = "android-context",
      text = "The device (Android 11 or later) and this computer must be on the same Wi-Fi network. "
        .. "On the device, open Settings › Developer options › Wireless debugging.",
    }),
  }
  if pairing.error then
    table.insert(view, ui.el("div", { role = "android-pair-failed", text = pairing.error }))
  else
    -- Local Network privacy keeps adb from discovering devices; pairing cannot work until it's fixed.
    if pairing.blocked then
      table.insert(view, ui.el("div", { role = "android-pair-blocked", text = pairing.blocked }))
    end
    table.insert(view, ui.el("strong", { role = "android-pair-title", text = "Pair with QR code" }))
    table.insert(
      view,
      ui.el("div", {
        role = "android-pair-steps",
        text = "Choose Pair device with QR code on the device, then scan this code.",
      })
    )
    if pairing.qr then
      table.insert(view, qr_node(pairing.qr))
    end
    table.insert(
      view,
      ui.el("div", { role = pairing.failed and "android-pair-failed" or "android-pair-status", text = pairing.status })
    )
    table.insert(view, ui.el("strong", { role = "android-pair-title", text = "Pair with pairing code" }))
    table.insert(
      view,
      ui.el("div", {
        role = "android-pair-steps",
        text = "Choose Pair device with pairing code on the device. It appears here while its code is showing.",
      })
    )
    if #pairing.devices == 0 then
      table.insert(view, ui.el("div", { role = "android-summary", text = "No device is showing a pairing code." }))
    else
      local rows = {}
      for index, device in pairing.devices do
        table.insert(
          rows,
          device_row("smartphone", "Device waiting to pair", device.name, device.address, false, {
            button("key", "Pair with pairing code…", "paircode-" .. index, state.busy),
          })
        )
      end
      table.insert(view, ui.node("col", { gap = "sm" }, rows))
    end
  end
  cx.canvas:set(state.pane, { view = ui.node("col", { role = "android-manager", gap = "md" }, view) })
end

-- What `devices` reads from the widget's state.
local function snapshot(state)
  local section = state.ios or {}
  return {
    last = widget.last,
    android = {
      listed = state.avds ~= nil,
      failed = state.failed == true,
      message = state.message,
      avds = state.avds or {},
      devices = state.devices or {},
    },
    ios = {
      listed = section.listed == true,
      failed = section.failed == true,
      message = section.message,
      simulators = section.simulators or {},
      devices = section.devices or {},
    },
  }
end

local function render(cx, state)
  -- The widget draws from its state at Tern's next render.
  if state.widget then
    tern.chrome.refresh()
    return
  end
  if not state.pane or not alive(cx, state) then
    return
  end
  if state.pairing then
    render_pairing(cx, state)
    return
  end
  local disabled = state.busy or state.failed
  local rows = {}
  for index, avd in state.avds or {} do
    local running = avd.serial ~= nil
    -- An emulator started elsewhere (Android Studio) has no gRPC token Tern can use: Show would
    -- open a pane with only that error, so it is off and the row says what to do.
    local outside = running and avd.embeddable == false
    local actions = running
        and {
          button("eye", "Show", "show-" .. index, disabled or outside),
          button("stop", "Stop", "stop-" .. index, disabled),
        }
      or {
        button("play", "Start", "start-" .. index, disabled),
        button("trash", "Delete…", "delete-" .. index, disabled),
      }
    local detail = avd.state
      .. (avd.serial and (" · " .. avd.serial) or "")
      .. (outside and " · started outside Tern: stop it and start it here to show it" or "")
    table.insert(rows, device_row("mi-android", "Virtual device", avd.name, detail, running, actions))
  end
  for index, device in state.devices or {} do
    local connected = device.state == "device"
    local actions = connected and { button("eye", "Show", "mirror-" .. index, disabled) } or {}
    local detail = (DEVICE_STATES[device.state] or device.state) .. " · " .. device.serial
    table.insert(
      rows,
      device_row("smartphone", "Physical device", device.name or device.serial, detail, connected, actions)
    )
  end
  -- A one-line summary under the list: what was found, and where physical devices come from.
  local summary
  if state.avds and not state.failed then
    local running = 0
    for _, avd in state.avds do
      running += avd.serial and 1 or 0
    end
    local virtual = #state.avds == 0 and "No virtual devices"
      or (#state.avds .. (#state.avds == 1 and " virtual device" or " virtual devices"))
    if running > 0 then
      virtual ..= ", " .. running .. " running"
    end
    local attached = #(state.devices or {})
    local physical = attached == 0 and "Connect a phone with USB debugging on, or pair one over Wi-Fi, to show it here."
      or (attached .. (attached == 1 and " physical device connected." or " physical devices connected."))
    summary = ui.el("div", { role = "android-summary", text = virtual .. ". " .. physical })
  end
  local controls = {}
  local configured_exists = false
  for _, avd in state.avds or {} do
    configured_exists = configured_exists or (state.project ~= nil and avd.name == state.project.avd)
  end
  if state.project and state.project.avd and not configured_exists then
    table.insert(
      controls,
      button("file-plus", "Create " .. state.project.avd .. " from the project", "configured", disabled)
    )
  end
  table.insert(controls, button("plus", "Create virtual device…", "create", disabled))
  table.insert(controls, button("wifi", "Pair device over Wi-Fi…", "pair", disabled))
  table.insert(controls, button("smartphone", "Device frame: " .. frame_style().label .. "…", "frame", state.busy))
  table.insert(
    controls,
    button("refresh", state.sdk and ("Refresh · SDK " .. state.sdk) or "Refresh", "refresh", state.busy, state.busy)
  )
  local header =
    { ui.node("col", { grow = 1 }, { ui.el("strong", { role = "android-heading", text = "Android devices" }) }) }
  for _, control in controls do
    table.insert(header, control)
  end
  local view = { ui.node("row", { role = "android-toolbar", gap = "xs" }, header) }
  if state.context then
    table.insert(view, ui.el("div", { role = "android-context", text = state.context.root }))
  end
  if state.message then
    table.insert(view, ui.el("div", { role = "android-status", text = state.message }))
  end
  table.insert(view, ui.node("col", { gap = "sm" }, rows))
  if summary then
    table.insert(view, summary)
  end
  -- The Android list failing (no SDK) leaves the iOS half usable.
  for _, node in ios.section(state, state.busy) do
    table.insert(view, node)
  end
  cx.canvas:set(state.pane, { view = ui.node("col", { role = "android-manager", gap = "md" }, view) })
end

-- `state.sdk`, once a `list` named it, stands in for the project on `start`, `wait` and Wi-Fi
-- pairing: those need only the SDK, and resolving the project again costs an `elide project
-- export` per member.
local function command_args(state, command, arguments)
  local config = configuration() or {}
  local argv = { settings.helper(config, "android"), command, "--json" }
  local known = state.sdk and (command == "start" or command == "wait" or command == "pairing" or command == "pair")
  if known then
    table.insert(argv, "--sdk")
    table.insert(argv, state.sdk)
  elseif config.android_sdk then
    table.insert(argv, "--sdk")
    table.insert(argv, plugin_path(config.android_sdk))
  end
  if state.context and not known then
    table.insert(argv, "--root")
    table.insert(argv, state.context.root)
    table.insert(argv, "--runtime")
    table.insert(argv, runtime_path(config))
  end
  for _, argument in arguments or {} do
    table.insert(argv, argument)
  end
  return argv
end

-- Runs the helper's `command`; `callback(current, value)` gets its JSON result. `failure(current,
-- message, value)`, when given, replaces the default failure handling (toast, `state.failed`,
-- the member picker); `value` is the helper's decoded error object, if any.
local function request(cx, state, command, arguments, callback, failure)
  if state.busy or not alive(cx, state) then
    return
  end
  local argv = command_args(state, command, arguments)
  state.busy = true
  state.message = nil
  render(cx, state)
  local function failed(current, message, value)
    if failure then
      state.busy = false
      failure(current, message, value)
      return
    end
    state.busy = false
    state.failed = command == "list" or state.failed
    state.message = message
    if current and alive(current, state) then
      current:toast("error", message)
      render(current, state)
    end
  end
  local ok, problem = pcall(function()
    tern.process.run(argv, { timeout_ms = 300000 }, function(result, current)
      state.busy = false
      if not current or not alive(current, state) then
        return
      end
      local decoded, value = pcall(tern.json.decode, result.stdout or "")
      if result.status ~= 0 or not decoded or type(value) ~= "table" then
        if failure then
          local message = decoded and type(value) == "table" and value.error
          failed(
            current,
            tostring(message or result.stderr or "Android helper failed; rebuild or configure the helper."),
            decoded and value or nil
          )
          return
        end
        if command == "list" and decoded and type(value) == "table" and type(value.projects) == "table" then
          local items = {}
          for _, member in value.projects do
            table.insert(items, { label = member.name .. " · " .. member.root, value = member.root })
          end
          state.failed, state.message = true, "Select an Android project to manage."
          render(current, state)
          current:pick({ placeholder = "Android workspace member", items = items }):next(function(item, err, fresh)
            if fresh and item and alive(fresh, state) then
              state.context = { root = item.value }
              if state.pane then
                tern.kv.set(key(fresh, state.pane), { context = state.context })
              end
              refresh(fresh, state)
            elseif fresh and err then
              fresh:toast("error", err)
            end
          end)
          return
        end
        local message = decoded and type(value) == "table" and value.error
        failed(current, tostring(message or result.stderr or "Android helper failed; rebuild or configure the helper."))
        return
      end
      state.message = nil
      callback(current, value)
    end)
  end)
  if not ok then
    failed(cx, tostring(problem))
  end
end

-- Lists the devices into the widget's state. The Android list runs on a state of its own, so a
-- manager's action is never refused as busy meanwhile; a failure (no SDK) shows in the widget's
-- tooltip rather than as a toast at each poll.
local function poll(cx)
  widget.polled = tern.now()
  if cx.hosts:current().kind ~= "local" then
    if not widget.remote then
      widget.remote = true
      tern.chrome.refresh()
    end
    return
  end
  widget.remote = false
  -- Another window may have recorded a later run.
  local stored = tern.kv.get(LAST)
  if
    type(stored) == "table"
    and type(stored.time) == "number"
    and (not widget.last or stored.time >= widget.last.time)
  then
    widget.last = stored
  end
  ios.refresh(cx, widget, true)
  widget.generation = (widget.generation or 0) + 1
  local generation = widget.generation
  request(cx, {}, "list", {}, function(current, value)
    if widget.generation ~= generation then
      return
    end
    widget.sdk, widget.avds, widget.devices = value.sdk, value.avds or {}, value.devices or {}
    widget.failed = false
    widget.message = value.warnings and #value.warnings > 0 and table.concat(value.warnings, "\n") or nil
    render(current, widget)
  end, function(current, message)
    if widget.generation ~= generation then
      return
    end
    widget.failed, widget.message, widget.avds, widget.devices = true, message, {}, {}
    if current then
      render(current, widget)
    end
  end)
end

refresh = function(cx, state)
  if state.widget then
    poll(cx)
    return
  end
  touch()
  ios.refresh(cx, state)
  request(cx, state, "list", {}, function(current, value)
    state.sdk, state.avds, state.devices, state.project =
      value.sdk, value.avds or {}, value.devices or {}, value.project
    state.failed = false
    state.message = value.warnings and #value.warnings > 0 and table.concat(value.warnings, "\n") or nil
    render(current, state)
  end)
end

-- Records `device` (`{ ios?, name?, serial?, udid?, physical? }`) as the last run's, unless a
-- later run is recorded. A marker whose emulator is not shown yet is listed again every 2 s; it is
-- recorded once.
local function ran(device, time)
  local last = widget.last
  if
    last
    and (
      last.time > time
      or (last.time == time and last.name == device.name and last.serial == device.serial and last.udid == device.udid)
    )
  then
    return
  end
  widget.last = {
    platform = device.ios and "ios" or "android",
    name = device.name,
    serial = device.serial,
    udid = device.udid,
    physical = device.physical == true,
    time = time,
  }
  tern.kv.set(LAST, widget.last)
  touch()
end

local function mutate(cx, state, command, arguments)
  request(cx, state, command, arguments, function(current, value)
    current:toast("info", value.message or "Done.")
    touch()
    if state.pane or state.widget then
      refresh(current, state)
    end
  end)
end

-- Leaves the pairing view; the helper's QR session ends with it.
local function stop_pairing(state)
  local pairing = state.pairing
  state.pairing = nil
  if pairing and pairing.child then
    pcall(function()
      pairing.child:kill()
    end)
  end
end

-- Opens the pairing view, fed by the helper's `pairing` JSON lines. The view is not kept in kv:
-- a reload returns to the list, and the helper ends when its stdin closes with the old VM.
local function start_pairing(cx, state)
  if state.pairing or not alive(cx, state) then
    return
  end
  local pairing = { status = "Starting…", devices = {} }
  state.pairing = pairing
  local function current_view(current)
    return current ~= nil and state.pairing == pairing and alive(current, state)
  end
  local ok, child = pcall(tern.process.spawn, command_args(state, "pairing"), {
    stdout = function(line, current)
      if not current_view(current) then
        return
      end
      local decoded, value = pcall(tern.json.decode, line)
      if not decoded or type(value) ~= "table" then
        return
      end
      if value.error then
        pairing.error = tostring(value.error)
      elseif value.event == "ready" then
        pairing.qr, pairing.status, pairing.failed = value.qr, "Waiting for the device to scan the code…", false
      elseif value.event == "devices" then
        pairing.devices = value.devices or {}
      elseif value.event == "discovery" then
        pairing.blocked = value.blocked and tostring(value.message) or nil
      elseif value.event == "pairing" then
        pairing.status, pairing.failed = "Pairing with " .. tostring(value.address) .. "…", false
      elseif value.event == "paired" then
        pairing.status = "Paired. Waiting for the device to connect…"
      elseif value.event == "failed" then
        pairing.status, pairing.failed = tostring(value.message), true
      elseif value.event == "connected" then
        stop_pairing(state)
        current:toast("info", "Connected " .. tostring(value.name or value.serial) .. " over Wi-Fi.")
        -- A request in flight refreshes the list when it ends.
        if state.busy then
          render(current, state)
        else
          refresh(current, state)
        end
        return
      end
      render(current, state)
    end,
    exit = function(result, current)
      pairing.child = nil
      if current_view(current) then
        pairing.error = pairing.error
          or (result.stderr ~= "" and result.stderr)
          or "Wi-Fi pairing stopped unexpectedly."
        render(current, state)
      end
    end,
  })
  if not ok then
    state.pairing = nil
    cx:toast("error", "Could not start Wi-Fi pairing.", tostring(child))
    return
  end
  pairing.child = child
  render(cx, state)
end

-- Pairs with a device that shows a pairing code: asks for its six digits.
local function pair_with_code(cx, state, device)
  cx:prompt({
    placeholder = "Wi-Fi pairing code shown on " .. device.name .. " (6 digits)",
    value = "",
    icon = "key",
    action = "pair",
  }):next(function(code, err, current)
    if not current then
      return
    end
    if err then
      current:toast("error", err)
      return
    end
    if code == nil then
      return
    end
    code = string.gsub(code, "%s", "")
    if not string.match(code, "^%d%d%d%d%d%d$") then
      current:toast("error", "The Wi-Fi pairing code is six digits.")
      return
    end
    request(current, state, "pair", { "--address", device.address, "--code", code }, function(done, value)
      done:toast("info", value.message or "Paired.")
      if value.serial then
        stop_pairing(state)
        refresh(done, state)
      elseif state.pairing then
        state.pairing.status, state.pairing.failed = value.message, false
        render(done, state)
      end
    end, function(done, message)
      if done and alive(done, state) then
        done:toast("error", message)
        if state.pairing then
          state.pairing.status, state.pairing.failed = message, true
        end
        render(done, state)
      end
    end)
  end)
end

-- Whether a pane is a Compose preview: the browser pane the window half opens on a session's
-- page, which it recognizes with the predicate it registers through `M.previews`.
local live_preview = function(_info): boolean
  return false
end

function M.previews(predicate)
  live_preview = predicate
end

local function is_preview(info)
  return not info.parked and live_preview(info)
end

-- The open Compose preview a device pane takes the place of: one in `tab` when given, else
-- preferably one in the current tab.
local function compose_pane(cx, tab)
  local only = tab ~= nil
  if not only then
    local focused = cx.session:focused()
    tab = focused and cx.session:tab_of(focused)
  end
  local found
  for _, info in cx.session:panes() do
    if is_preview(info) then
      if info.tab == tab then
        return info.pane
      end
      if not only then
        found = found or info.pane
      end
    end
  end
  return found
end

-- Whether a pane is a display's for `device`: a program pane titled `NAME · SERIAL`, or the
-- name (an emulator starting) or serial (a device connecting) alone until the display knows both.
-- Shells and the workspace toolbar are titled after their project, the default name of its AVD.
local function shows(info, device)
  if info.kind ~= "agent" then
    return false
  end
  if device.ios then
    return info.title == ios.title(device)
  end
  local title = info.title
  if device.physical then
    return device.serial ~= nil and (title == device.serial or title == (device.name or "") .. " · " .. device.serial)
  end
  local prefix = (device.name or "") .. " · "
  return device.name ~= nil and (title == device.name or string.sub(title, 1, #prefix) == prefix)
end

local function display_key(device)
  if device.ios then
    return "ios:" .. device.udid
  end
  return device.physical and device.serial or ("avd:" .. device.name)
end

local function displays_key(cx)
  return DISPLAYS .. ":" .. cx:window_key()
end

-- The tab on screen: the focused pane's.
local function screen_tab(cx)
  local focused = cx.session:focused()
  return focused and cx.session:tab_of(focused)
end

-- Whether `pane` is in the tab on screen. Only there does a device pane take the focus: focusing
-- a pane in another tab switches to that tab, away from what the user is doing.
local function on_screen(cx, pane)
  local tab = screen_tab(cx)
  return tab ~= nil and cx.session:tab_of(pane) == tab
end

-- The devices an open device pane outside `tab` shows (parked ones included), by `display_key`:
-- they belong to that tab's work, so a Run from `tab` leaves them alone.
local function held(cx, tab)
  local found = {}
  for id, display in displays do
    local info = cx.session:pane(display.pane)
    if info and info.exited == nil and info.tab ~= tab then
      found[id] = display
    end
  end
  return found
end

-- The open iOS simulator display in `near`'s tab: the pane a run's simulator takes the place of,
-- so runs reuse one simulator pane rather than opening one per simulator. One in another tab
-- belongs to that tab's work. A display is recorded in `displays`, or (after a plugin reload)
-- titled `NAME · <first 8 of the UDID>`.
local function simulator_pane(cx, near)
  local tab = near and cx.session:pane(near) and cx.session:tab_of(near)
  if not tab then
    return nil
  end
  local recorded = {}
  for _, known in displays do
    if known.ios then
      recorded[known.pane] = true
    end
  end
  for _, info in cx.session:panes() do
    local titled = type(info.title) == "string" and string.find(info.title, " · %x%x%x%x%x%x%x%x$") ~= nil
    if info.kind == "agent" and info.exited == nil and info.tab == tab and (recorded[info.pane] or titled) then
      return info.pane
    end
  end
  return nil
end

-- Records `device`'s pane, closes the panes it replaces (`closing`) and focuses it when its tab is
-- on screen.
local function finish(cx, device, pane, closing)
  displays[display_key(device)] = {
    pane = pane,
    name = device.name,
    serial = device.serial,
    physical = device.physical == true,
    ios = device.ios == true,
    udid = device.udid,
  }
  tern.kv.set(displays_key(cx), displays)
  for _, closed in closing do
    if closed ~= pane and cx.session:pane(closed) then
      cx.layout:close(closed)
    end
  end
  if on_screen(cx, pane) then
    cx.layout:focus(pane)
  end
end

-- The device pane being launched: { device, closing, before = pane ids before the split, expires }.
local launching

-- Finishes `launching` with `pane`, unless the pane existed before the split, it expired, or it
-- is not a command pane (`agent`, as the display's is): a terminal the user opened meanwhile is
-- not taken for the display.
local function launched(cx, pane)
  local launch = launching
  local info = cx.session:pane(pane)
  local ours = info == nil or info.kind == nil or info.kind == "agent"
  if launch and ours and not launch.before[pane] and os.clock() < launch.expires then
    launching = nil
    finish(cx, launch.device, pane, launch.closing)
  end
end

-- Opens the device's pane: a terminal running the helper's display. A running AVD is shown over
-- its emulator's gRPC endpoint, one with `start` is started there first, with its progress; a
-- physical device (`physical`) is mirrored over adb. The pane takes the place of an open Compose
-- preview, else of `replace` (the manager it was chosen in); `replace` closes either way. With
-- `previews` (a run's device) it takes the place of one in `target`'s tab only, and every open
-- Compose preview in that tab closes; a device another tab already shows stays there. Without a
-- place it opens beside `target` when given, else beside the focused pane. Nothing switches tabs:
-- the pane takes the focus only in the tab on screen. `context` is the manager's project, whose
-- SDK a start uses.
local function show(cx, device, replace, context, target, previews)
  if not device.ios and not device.serial and not device.start then
    return
  end
  replace = replace and cx.session:pane(replace) and replace
  local tab = previews and target and cx.session:pane(target) and cx.session:tab_of(target) or nil
  local place = (if previews then (tab and compose_pane(cx, tab)) else compose_pane(cx)) or replace
  -- A list without holes: entries are appended below.
  local closing = {}
  if place then
    table.insert(closing, place)
  end
  if replace and replace ~= place then
    table.insert(closing, replace)
  end
  if previews then
    for _, info in cx.session:panes() do
      if is_preview(info) and info.tab == tab then
        table.insert(closing, info.pane)
      end
    end
  end
  local known = displays[display_key(device)]
  local pane = known and known.pane
  local info = pane and cx.session:pane(pane)
  if not info or info.exited ~= nil or not shows(info, device) then
    pane = nil
    -- A plugin reload forgets `displays`; the display titles its pane after the device.
    for _, candidate in cx.session:panes() do
      if candidate.exited == nil and shows(candidate, device) then
        pane = candidate.pane
        break
      end
    end
  end
  if pane and tab and cx.session:tab_of(pane) ~= tab then
    -- The run deployed to a device another tab shows: that tab's work keeps its pane.
    cx:toast(
      "info",
      (device.name or device.serial) .. " is shown in another tab.",
      "This run installed its app there; the device's view stays in that tab."
    )
    return
  end
  -- A view that could not open its device says so in its title (android/display.ts): a new one
  -- takes its place.
  local label = if device.ios then ios.title(device) elseif device.physical then device.serial else device.name
  for _, candidate in (if label then cx.session:panes() else {}) do
    if candidate.kind == "agent" and candidate.title == label .. " (failed)" then
      place = place or candidate.pane
      table.insert(closing, candidate.pane)
    end
  end
  if pane then
    if place and place ~= pane then
      cx.layout:move(pane, place, "swap", { focus = on_screen(cx, place) })
    end
    finish(cx, device, pane, closing)
    return
  end
  local config = configuration() or {}
  local argv
  if device.ios then
    argv = ios.argv(device, frame_style().value)
  else
    argv = { settings.helper(config, "android"), "display" }
    local function add(...)
      for _, value in { ... } do
        table.insert(argv, value)
      end
    end
    add("--frame", frame_style().value)
    if device.physical or device.start then
      if config.android_sdk then
        add("--sdk", plugin_path(config.android_sdk))
      elseif device.physical and device.sdk then
        -- An announced phone is mirrored over the adb of the SDK Elide used.
        add("--sdk", device.sdk)
      end
    end
    if device.physical then
      add("--serial", device.serial)
    elseif device.start then
      add("--name", device.name, "--start")
      if context then
        add("--root", context.root, "--runtime", runtime_path(config))
      end
    else
      add("--serial", device.serial, "--name", device.name)
    end
  end
  local command = {}
  for _, value in argv do
    table.insert(command, "'" .. string.gsub(value, "'", "'\"'\"'") .. "'")
  end
  local spec = { command = "exec " .. table.concat(command, " ") }
  -- The first pane a window launches with a command waits for Tern to read the login shell's
  -- environment (a second or more for an interactive zsh), and Tern has no asynchronous split.
  -- That can outlast this hook's wall-time budget, and Tern then aborts the hook as the split
  -- returns; the new pane's `pane_created` then finishes the launch.
  local before = {}
  for _, info in cx.session:panes() do
    before[info.pane] = true
  end
  launching = { device = device, closing = closing, before = before, expires = os.clock() + 10 }
  local beside = place or (target and cx.session:pane(target) and target) or cx.session:focused()
  local pane = if beside
    then cx.layout:split(beside, "right", spec, { focus = on_screen(cx, beside) })
    else cx.layout:new_tab(spec)
  if pane then
    launched(cx, pane)
  elseif launching then
    launching = nil
    cx:toast("error", "Could not open " .. (device.name or device.serial) .. ".")
  end
end

-- The answer given last to "stop the device whose pane closed?", offered first the next time,
-- for emulators and simulators alike.
local CLOSE_CHOICE = "devices:close-choice"

-- Asks whether to stop a device whose pane closed (`what`, as "Emulator Pixel"): `stop_label` or
-- `keep_label`, the last answer first and checked. `stop(cx)` stops it.
local function offer_close(cx, what, stop_label, keep_label, stop)
  local last = tern.kv.get(CLOSE_CHOICE)
  local items = {
    { label = stop_label, value = "stop", icon = "stop", current = last == "stop" },
    { label = keep_label, value = "keep", icon = "play", current = last == "keep" },
  }
  if last == "keep" then
    items = { items[2], items[1] }
  end
  cx:pick({ placeholder = what .. " is still running", icon = "smartphone", items = items })
    :next(function(item, err, fresh)
      if item then
        tern.kv.set(CLOSE_CHOICE, item.value)
      end
      if fresh and item and item.value == "stop" then
        stop(fresh)
      elseif fresh and err then
        fresh:toast("error", err)
      end
    end)
end

-- Asks whether to stop the emulator whose pane closed, unless it is not running.
local function offer_stop(cx, name)
  local state = {}
  request(cx, state, "list", {}, function(current, value)
    local serial
    for _, avd in value.avds or {} do
      if avd.name == name and avd.serial then
        serial = avd.serial
      end
    end
    if not serial then
      return
    end
    -- An AVD is often named after its app: the prompt says it is the emulator.
    offer_close(current, "Emulator " .. name, "Stop emulator " .. name, "Keep the emulator running", function(fresh)
      request(fresh, state, "stop", { "--name", name, "--serial", serial }, function(done, result)
        done:toast("info", result.message or ("Stopped " .. name .. "."))
        touch()
        for _, entry in entries do
          refresh(done, entry)
        end
      end)
    end)
  end)
end

local function selected(cx, state, command, avd)
  if command == "show" then
    show(cx, avd, state.pane)
    return
  end
  if command == "start" then
    -- The device pane opens at once and shows the start's progress.
    show(cx, { name = avd.name, start = true }, state.pane, state.context)
    return
  end
  local arguments = { "--name", avd.name }
  if command == "stop" and avd.serial then
    table.insert(arguments, "--serial")
    table.insert(arguments, avd.serial)
  end
  if command ~= "delete" then
    mutate(cx, state, command, arguments)
    return
  end
  cx:pick({
    placeholder = "Delete " .. avd.name .. " and all its data?",
    items = {
      { label = "Cancel", value = "cancel" },
      { label = "Delete " .. avd.name, value = "delete" },
    },
  }):next(function(item, err, current)
    if current and item and item.value == "delete" and alive(current, state) then
      table.insert(arguments, "--yes")
      mutate(current, state, "delete", arguments)
    elseif current and err then
      current:toast("error", err)
    end
  end)
end

local function create(cx, state)
  request(cx, state, "images", {}, function(current, value)
    render(current, state)
    local items = {}
    for _, image in value.images or {} do
      table.insert(items, { label = image.id, value = image.id })
    end
    if #items == 0 then
      current:toast("info", "No installed system images. Install one with Android Studio or sdkmanager first.")
      return
    end
    current:pick({ placeholder = "System image", items = items }):next(function(image, err, fresh)
      if err and fresh then
        fresh:toast("error", err)
      elseif image and fresh and alive(fresh, state) then
        request(fresh, state, "profiles", {}, function(profiles_cx, profiles)
          render(profiles_cx, state)
          local devices = {}
          for _, profile in profiles.profiles or {} do
            table.insert(devices, { label = profile.name or profile.id, value = profile.id })
          end
          profiles_cx
            :pick({ placeholder = "Hardware profile", items = devices })
            :next(function(device, device_err, next_cx)
              if device_err and next_cx then
                next_cx:toast("error", device_err)
              elseif device and next_cx and alive(next_cx, state) then
                next_cx
                  :prompt({
                    placeholder = "Device name (letters, digits, dot, dash, underscore)",
                    value = "",
                    action = "create",
                  })
                  :next(function(name, name_err, final)
                    if name_err and final then
                      final:toast("error", name_err)
                    elseif final and name and name ~= "" and alive(final, state) then
                      local arguments = { "--name", name, "--image", image.value }
                      if device.value ~= "" then
                        table.insert(arguments, "--device")
                        table.insert(arguments, device.value)
                      end
                      mutate(final, state, "create", arguments)
                    end
                  end)
              end
            end)
        end)
      end
    end)
  end)
end

-- Asks for the frame style of device views opened from now on; re-renders `state`'s manager when given.
local function choose_frame(cx, state)
  local current = frame_style().value
  local items = {}
  for _, style in FRAMES do
    table.insert(
      items,
      { label = style.label, detail = style.detail, value = style.value, current = style.value == current }
    )
  end
  cx:pick({ placeholder = "Device frame", icon = "smartphone", items = items }):next(function(item, err, fresh)
    if err and fresh then
      fresh:toast("error", err)
    elseif item and fresh then
      tern.kv.set(FRAME, item.value)
      fresh:toast("info", "Device frame: " .. item.label, "Applies to device views opened from now on.")
      if state and alive(fresh, state) then
        render(fresh, state)
      end
    end
  end)
end

local function local_host(cx)
  if cx.hosts:current().kind == "local" then
    return true
  end
  cx:toast("info", "Android device management requires a local host.")
  return false
end

-- Whether the manifest at `root`, or a workspace member's it lists, mentions Android at all: a
-- cheap filter, so projects without Android skip the helper (which evaluates the manifests with
-- the runtime). A member pattern the filter cannot follow counts as Android; the helper decides.
function M.declared(root)
  local function manifest(directory)
    local ok, text = pcall(tern.fs.read, directory .. "/elide.pkl", 1048576)
    return ok and text or nil
  end
  local text = manifest(root)
  if not text then
    return false
  end
  if string.find(text, "android", 1, true) then
    return true
  end
  local members = string.match(text, "members%s*{(.-)}")
  for member in string.gmatch(members or "", '"([^"]+)"') do
    if string.find(member, "[*?%[]") then
      return true
    end
    local inner = manifest(if string.sub(member, 1, 1) == "/" then member else root .. "/" .. member)
    if inner and string.find(inner, "android", 1, true) then
      return true
    end
  end
  return false
end

-- The Run whose device pane is armed but whose page has not opened yet: `{ plan, before = pane ids
-- before the page's split, expires }`. Once its page opens, the follow watches that page on its own
-- (`page`, and `plain`: when a page still without a surface counts as plain output), and another
-- Run can arm meanwhile.
local following

-- Opens `follow`'s device pane in the place of a Compose preview in the editor's tab
-- (`plan.beside`, set by the Run), closing every other one, else right of the editor; without
-- one, right of the page.
local function reveal(cx, follow)
  local plan = follow.plan
  if plan.display and cx.session:pane(follow.page) then
    local beside = plan.beside and cx.session:pane(plan.beside) and plan.beside or follow.page
    show(cx, plan.display, nil, plan.context, beside, true)
  end
end

-- Prepares the device an Android project's Run deploys to, by Elide's own choice of device but
-- inside Tern: one attached device (a running emulator or a phone) is used; none starts the
-- project's AVD for the embedded emulator, creating it from the project when missing; several
-- prefer the project's AVD, else ask. A device whose pane is in another tab (`held`) is not
-- attached as far as the Run goes: that tab's work uses it; when the project's own emulator is one,
-- the Run asks before deploying there. A workspace with several Android projects first asks which
-- one runs, offering the last one chosen there first; a project with several applications then
-- asks which one (`apps.choose`), before any device starts. Calls `done(cx, plan)` once: `{ root,
-- args, display? }` (`root` is the chosen project's, `args` select the device and the chosen
-- application for `elide run`, `display` is the device pane `M.follow` opens once the Run page's
-- build is done), nil when the project is not Android, false when the run cannot go ahead (a
-- toast says why, unless the user cancelled). Nothing waits for a boot: the project's AVD boots
-- while the build runs, and `--emulator` makes Elide wait for it, so the Run page shows the build
-- from its start.
function M.run_device(cx, context, done)
  if not local_host(cx) then
    done(cx, false)
    return
  end
  -- The Run opens in the tab on screen.
  local tab = screen_tab(cx)
  local state = { context = context }
  local function fail(current, message)
    if current then
      current:toast("error", "Could not prepare an Android device.", message)
      done(current, false)
    end
  end
  -- Reports `plan`, its `args` ending with the application chosen for the run, when one was.
  local function finish(current, plan)
    if state.app then
      table.insert(plan.args, state.app.artifact)
    end
    done(current, plan)
  end
  -- Reports the plan for `device`; `start` starts the project's AVD first. The page opens as soon
  -- as the emulator holds the AVD, before adb lists it: Elide's `--emulator` adopts an emulator
  -- holding the AVD rather than booting its own, and the device pane, which finds it by name,
  -- opens once the build is done.
  local function embed(current, device, root, project_avd, start)
    local plan = { root = root, context = state.context }
    if start then
      current:toast("info", "Starting " .. device.name .. "…")
      request(current, state, "start", { "--name", device.name, "--held" }, function(fresh)
        plan.args, plan.display = { "--emulator" }, { name = device.name, start = true }
        finish(fresh, plan)
      end, fail)
      return
    end
    local display = device.embeddable and { name = device.name, serial = device.serial } or nil
    if not display and not device.physical then
      current:toast(
        "info",
        device.name .. " runs outside Tern, so no device pane opens.",
        "Stop it and start it from the device manager to see it in Tern."
      )
    end
    if not device.physical and device.name == project_avd then
      plan.args, plan.display = { "--emulator" }, display
      finish(current, plan)
      return
    end
    -- Elide installs on a `--device` as soon as adb lists it; another emulator may still boot.
    if not device.physical and device.state ~= "running" then
      current:toast("info", "Waiting for " .. device.name .. " to finish booting…")
    end
    request(current, state, "wait", { "--serial", device.serial }, function(fresh, value)
      plan.args, plan.display = { "--device=" .. value.serial }, display
      finish(fresh, plan)
    end, fail)
  end
  -- The project chosen last in this workspace, kept across reloads.
  local remembered = "android:run-project:" .. context.root
  local prepare
  -- Asks which of the workspace's Android `projects` runs, the last one chosen first, then
  -- prepares its device.
  local function choose(current, projects)
    local last = tern.kv.get(remembered)
    local items = {}
    for _, member in projects do
      local path = member.root
      if string.sub(path, 1, #context.root + 1) == context.root .. "/" then
        path = string.sub(path, #context.root + 2)
      end
      -- The directory says nothing more when the project is named after it.
      local detail = if path ~= member.name then path else nil
      local item = { label = member.name, detail = detail, value = member.root, current = member.root == last }
      table.insert(items, if item.current then 1 else #items + 1, item)
    end
    current
      :pick({ placeholder = "Run which Android project?", icon = "smartphone", action = "run", items = items })
      :next(function(item, err, fresh)
        if not fresh then
          return
        end
        if not item then
          if err then
            fresh:toast("error", err)
          end
          done(fresh, false)
          return
        end
        tern.kv.set(remembered, item.value)
        state.context = { root = item.value }
        prepare(fresh)
      end)
  end
  -- Chooses among the devices the helper listed (`value`) and reports the plan.
  local function devices(current, value)
    local project = value.project
    local taken = held(current, tab)
    -- The project's emulator, running but shown in another tab.
    local elsewhere
    local candidates = {}
    for _, avd in value.avds or {} do
      if avd.serial then
        local candidate =
          { name = avd.name, serial = avd.serial, state = avd.state, embeddable = avd.embeddable == true }
        if not taken["avd:" .. avd.name] then
          table.insert(candidates, candidate)
        elseif avd.name == project.avd then
          elsewhere = candidate
        end
      end
    end
    for _, device in value.devices or {} do
      if device.state == "device" and not taken[device.serial] then
        table.insert(candidates, { name = device.name, serial = device.serial, physical = true })
      end
    end
    if #candidates == 0 and elsewhere then
      current
        :pick({
          placeholder = elsewhere.name .. " is shown in another tab",
          icon = "smartphone",
          items = {
            { label = "Cancel", value = "cancel" },
            { label = "Run on " .. elsewhere.name .. " anyway", value = "run", icon = "play" },
          },
        })
        :next(function(item, err, fresh)
          if not fresh then
            return
          end
          if item and item.value == "run" then
            embed(fresh, elsewhere, project.root, project.avd, false)
            return
          end
          if err then
            fresh:toast("error", err)
          end
          done(fresh, false)
        end)
      return
    end
    if #candidates == 0 then
      local exists = false
      for _, avd in value.avds or {} do
        exists = exists or avd.name == project.avd
      end
      if exists then
        embed(current, { name = project.avd }, project.root, project.avd, true)
      else
        current:toast("info", "Creating " .. project.avd .. " from the project…")
        request(current, state, "create", {}, function(fresh)
          embed(fresh, { name = project.avd }, project.root, project.avd, true)
        end, fail)
      end
      return
    end
    local chosen = #candidates == 1 and candidates[1] or nil
    for _, candidate in candidates do
      if not chosen and not candidate.physical and candidate.name == project.avd then
        chosen = candidate
      end
    end
    if chosen then
      embed(current, chosen, project.root, project.avd, false)
      return
    end
    local items = {}
    for _, candidate in candidates do
      local label = candidate.name and (candidate.name .. " · " .. candidate.serial) or candidate.serial
      table.insert(items, { label = label, value = candidate.serial })
    end
    current
      :pick({ placeholder = "Run " .. project.name .. " on", icon = "smartphone", items = items })
      :next(function(item, err, fresh)
        if not fresh then
          return
        end
        for _, candidate in candidates do
          if item and candidate.serial == item.value then
            embed(fresh, candidate, project.root, project.avd, false)
            return
          end
        end
        if err then
          fresh:toast("error", err)
        end
        done(fresh, false)
      end)
  end
  function prepare(from)
    request(from, state, "list", {}, function(current, value)
      local project = value.project
      state.sdk = value.sdk
      -- The application first: a dismissed picker leaves no emulator starting.
      apps.choose(current, runtime_path(configuration() or {}), project.root, function(chosen, app)
        if app == false then
          done(chosen, false)
        elseif app and app.platform ~= "android" then
          -- The project builds for another platform too, and that application was chosen.
          ios.run_device(chosen, project.root, app, function(fresh, args)
            if args == false then
              done(fresh, false)
              return
            end
            table.insert(args, app.artifact)
            done(fresh, { root = project.root, context = state.context, args = args })
          end)
        else
          state.app = app or nil
          devices(chosen, value)
        end
      end)
    end, function(current, message, value)
      if not current then
        return
      end
      if type(value) == "table" and value.code == "not-android" then
        done(current, nil)
      elseif type(value) == "table" and type(value.projects) == "table" and #value.projects > 0 then
        choose(current, value.projects)
      else
        fail(current, message)
      end
    end)
  end
  prepare(cx)
end

-- Arms `plan`'s device pane before the Run page's split; `M.followed` (or the page's
-- `pane_created`, when Tern aborted the hook at the split) starts watching the page.
function M.follow(cx, plan)
  local before = {}
  for _, info in cx.session:panes() do
    before[info.pane] = true
  end
  following = { plan = plan, before = before, expires = os.clock() + 30 }
end

-- Whether the Run page `pane` shows node `id` of its surface.
local function shown(cx, pane, id)
  return type(cx.session:surface(pane, { root = id, depth = 0 })) == "table"
end

-- Polls a Run's page until its build is done: the Run page keys its bar `program` past a finished
-- build, the program (an Android deploy) running. A page that shows a summary instead ended
-- without one, and so did a pane that closed or exited; neither gets the device pane. A runtime
-- without the page prints plain output, with nothing to wait for.
local function watch(cx, follow)
  local info = cx.session:pane(follow.page)
  if not info or info.exited ~= nil then
    return
  end
  local read = cx.session:read(follow.page, { lines = 1, max_chars = 1 })
  if type(read) == "table" and read.surface then
    if shown(cx, follow.page, "main.activity.program") then
      reveal(cx, follow)
      return
    elseif shown(cx, follow.page, "main.activity.summary") then
      return
    end
  elseif os.clock() >= follow.plain then
    reveal(cx, follow)
    return
  end
  tern.timer(500, function(current)
    if current then
      watch(current, follow)
    end
  end)
end

-- Starts watching the Run page `pane` for the armed device pane. A nil `pane` (the page did not
-- open) disarms it.
function M.followed(cx, pane)
  local follow = following
  if not follow or (pane and follow.before[pane]) then
    return
  end
  following = nil
  if not pane or os.clock() >= follow.expires then
    return
  end
  -- The Run page opens its surface as it starts; a pane still without one is plain output.
  follow.page, follow.plain = pane, os.clock() + 3
  watch(cx, follow)
end

-- Markers Elide leaves in the directory the host's spawn hook names (ELIDE_ANDROID_EMULATOR_ANNOUNCE)
-- once a command settles on a device. An emulator, booted through the launcher or adopted running,
-- is `<AVD>.json`, `{ name, serial, pane, sdk, time }`; a physical device is `@<serial>.json`,
-- `{ physical = true, serial, pane, sdk, time }`, with no `name`. `pane` is the pane the command ran
-- in and `sdk` the SDK it used. However that command was started (typed, wrapped, Run again,
-- `elide build android-emulator`), the window showing the pane opens the device pane beside it. A
-- marker no window claims expires.
local STARTED = tern.plugin.data .. "/android/started"
local STARTED_SECONDS = 120

-- Shows AVD `name` beside `pane` once adb lists its emulator and it advertises a display. A
-- booting emulator registers seconds after `start --held` returns, hence `tries`, two seconds
-- apart. `sdk` is the SDK Elide used, so the lookup asks the same adb. A listed emulator is recorded
-- as the last run's device (`time` is the marker's); a marker alone is not, as tests leak them.
local function show_started(cx, pane, name, sdk, tries, time)
  local arguments = {}
  if type(sdk) == "string" and not (configuration() or {}).android_sdk then
    arguments = { "--sdk", sdk }
  end
  request(cx, {}, "list", arguments, function(current, value)
    for _, avd in value.avds or {} do
      if avd.name == name and avd.serial then
        ran({ name = name, serial = avd.serial }, time)
        if avd.embeddable then
          show(current, { name = name, serial = avd.serial }, nil, nil, pane, true)
          return
        end
      end
    end
    if tries > 1 then
      tern.timer(2000, function(fresh)
        if fresh and fresh.session:pane(pane) then
          show_started(fresh, pane, name, sdk, tries - 1, time)
        end
      end)
    end
  end, function(current, message)
    if current then
      current:toast("error", "Could not show " .. name .. ": " .. tostring(message))
    end
  end)
end

-- Shows physical device `serial` beside `pane`, mirrored over the same adb as `sdk`, once adb lists
-- it ready: a phone still asking to allow USB debugging is `unauthorized`, hence `tries`, two
-- seconds apart. A listed device is recorded as the last run's.
local function show_attached(cx, pane, serial, sdk, tries, time)
  local arguments = {}
  if type(sdk) ~= "string" or (configuration() or {}).android_sdk then
    sdk = nil
  else
    arguments = { "--sdk", sdk }
  end
  request(cx, {}, "list", arguments, function(current, value)
    for _, device in value.devices or {} do
      if device.serial == serial and device.state == "device" then
        ran({ name = device.name, serial = serial, physical = true }, time)
        show(current, { name = device.name, serial = serial, physical = true, sdk = sdk }, nil, nil, pane, true)
        return
      end
    end
    if tries > 1 then
      tern.timer(2000, function(fresh)
        if fresh and fresh.session:pane(pane) then
          show_attached(fresh, pane, serial, sdk, tries - 1, time)
        end
      end)
    end
  end, function(current, message)
    if current then
      current:toast("error", "Could not show " .. serial .. ": " .. tostring(message))
    end
  end)
end

-- Claims the markers naming a pane of this window, each second.
function M.watch_started(cx)
  if cx.hosts:current().kind == "local" and tern.fs.exists(STARTED) then
    for _, file in tern.fs.list(STARTED) do
      local path = STARTED .. "/" .. file
      if string.sub(file, -5) == ".json" then
        local ok, marker = pcall(function()
          return tern.json.decode(tern.fs.read(path, 4096))
        end)
        local valid = ok
          and type(marker) == "table"
          and (type(marker.name) == "string" or (marker.physical == true and type(marker.serial) == "string"))
          and type(marker.pane) == "number"
          and type(marker.time) == "number"
        if not valid or os.time() - marker.time > STARTED_SECONDS then
          pcall(tern.fs.remove, path)
        elseif cx.session:pane(marker.pane) then
          pcall(tern.fs.remove, path)
          if marker.physical == true then
            show_attached(cx, marker.pane, marker.serial, marker.sdk, 30, marker.time)
          else
            show_started(cx, marker.pane, marker.name, marker.sdk, 30, marker.time)
          end
        end
      end
    end
  end
  -- The widget lists while Tern renders it (it is in the bar), every 15 s or at once after a change.
  if widget.wanted and (not widget.polled or tern.now() - widget.polled >= 15000) then
    widget.wanted = false
    poll(cx)
  end
  tern.timer(1000, function(current)
    if current then
      M.watch_started(current)
    end
  end)
end

function M.open(cx, context, target)
  if not local_host(cx) then
    return nil
  end
  for _, canvas in cx.canvas:list() do
    local existing = canvas.owner == tern.plugin.id and (entries[canvas.pane] or tern.kv.get(key(cx, canvas.pane)))
    local same = existing and (existing.context and existing.context.root or "") == (context and context.root or "")
    if same then
      existing.pane = canvas.pane
      entries[canvas.pane] = existing
      cx.layout:focus(canvas.pane)
      refresh(cx, existing)
      return canvas.pane
    end
  end
  local pane, problem = cx.canvas:open({
    title = "Devices",
    about = context and context.root or "Device manager",
    view = ui.node("col", { role = "android-manager" }, {}),
    target = target,
    dir = "right",
    focus = true,
  })
  if not pane then
    cx:toast("error", problem or "Could not open the device manager.")
    return nil
  end
  local state = { pane = pane, context = context }
  entries[pane] = state
  tern.kv.set(key(cx, pane), { context = context })
  refresh(cx, state)
  return pane
end

function M.install(config, path, runtime)
  configuration, plugin_path, runtime_path = config, path, runtime
  ios.install(config, {
    button = button,
    device_row = device_row,
    render = render,
    alive = alive,
    show = show,
    simulator_pane = simulator_pane,
    screen_tab = screen_tab,
    held = held,
    offer_close = offer_close,
    entries = entries,
    frame_style = frame_style,
    local_host = local_host,
    ran = ran,
    touch = touch,
  })
  local stored = tern.kv.get(LAST)
  widget.last = type(stored) == "table" and stored or nil
  -- QR modules are 6 px with a 4-module quiet zone, black on white in either theme: a scanner
  -- needs dark on light.
  local widths = {}
  for modules = 1, 29 do
    table.insert(
      widths,
      string.format('[data-role="android-qr-row"] > [data-w="%d"] { width: %dpx; }\n', modules, modules * 6)
    )
  end
  tern.css("android-manager", [[
    [data-role="android-manager"] { padding: 16px 20px; overflow: auto; font-family: system-ui, sans-serif; max-width: 960px; }
    [data-role="android-toolbar"] { align-items: center; padding-bottom: 8px; border-bottom: 1px solid var(--l2); }
    [data-role="android-heading"] { font-size: 15px; font-weight: 600; }
    [data-role="android-context"], [data-role="android-summary"] { overflow-wrap: anywhere; color: var(--t2); font-size: 12px; }
    [data-role="android-device"] { padding: 8px 0; border-bottom: 1px solid var(--l2); align-items: center; flex-wrap: wrap; }
    [data-role="android-device-kind"] { flex: none; color: var(--t2); }
    [data-role="android-device-info"] { min-width: 140px; }
    [data-role="android-device-name"] { overflow-wrap: anywhere; font-size: 13px; }
    [data-role="android-device-actions"] { flex-wrap: wrap; }
    [data-role="android-running"] { color: var(--ok); font-size: 12px; }
    [data-role="android-stopped"] { color: var(--t2); font-size: 12px; }
    [data-role="android-status"] { font-size: 12px; overflow-wrap: anywhere; white-space: pre-wrap; }
    [data-role="android-pair-title"] { font-size: 13px; font-weight: 600; padding-top: 4px; }
    [data-role="android-pair-steps"], [data-role="android-pair-status"] { color: var(--t2); font-size: 12px; overflow-wrap: anywhere; }
    [data-role="android-pair-failed"], [data-role="android-pair-blocked"] { color: var(--bad); font-size: 12px; overflow-wrap: anywhere; white-space: pre-wrap; }
    [data-role="android-qr"] { box-sizing: content-box; width: 174px; padding: 24px; background: #fff; border-radius: 6px; align-self: flex-start; flex: none; }
    [data-role="android-qr-row"] { display: flex; height: 6px; }
    [data-role="android-qr-row"] > * { flex: none; height: 6px; }
    [data-role="android-qr-ink"] { background: #000; }
  ]] .. table.concat(widths))
  tern.command({
    id = "android",
    title = "Show device manager",
    icon = "smartphone",
    run = function(cx)
      M.open(cx)
    end,
  })
  tern.command({
    id = "android_frame",
    title = "Set device frame style",
    icon = "smartphone",
    run = function(cx)
      choose_frame(cx)
    end,
  })
  for _, spec in
    {
      { id = "create", title = "Create virtual device" },
      { id = "start", title = "Start virtual device" },
      { id = "show", title = "Show Android device" },
      { id = "stop", title = "Stop virtual device" },
      { id = "delete", title = "Delete virtual device" },
    }
  do
    tern.command({
      id = "android_" .. spec.id,
      title = spec.title,
      run = function(cx)
        if not local_host(cx) then
          return
        end
        local state = {}
        if spec.id == "create" then
          create(cx, state)
          return
        end
        request(cx, state, "list", {}, function(current, value)
          local items = {}
          local devices = {}
          for _, avd in value.avds or {} do
            local running = avd.serial ~= nil
            local wants_running = spec.id == "stop" or spec.id == "show"
            -- Show cannot embed an emulator started outside Tern (see `render`).
            if wants_running == running and not (spec.id == "show" and avd.embeddable == false) then
              local id = avd.serial or avd.name
              devices[id] = avd
              table.insert(items, { label = avd.name .. (avd.serial and (" · " .. avd.serial) or ""), value = id })
            end
          end
          if spec.id == "show" then
            for _, device in value.devices or {} do
              if device.state == "device" then
                devices[device.serial] = { name = device.name, serial = device.serial, physical = true }
                local label = device.name and (device.name .. " · " .. device.serial) or device.serial
                table.insert(items, { label = label, value = device.serial })
              end
            end
          end
          if #items == 0 then
            current:toast("info", "No matching devices. Open the device manager to refresh or create one.")
            return
          end
          current:pick({ placeholder = spec.title, items = items }):next(function(item, err, fresh)
            if err and fresh then
              fresh:toast("error", err)
            elseif item and fresh and devices[item.value] then
              selected(fresh, state, spec.id, devices[item.value])
            end
          end)
        end)
      end,
    })
  end
  -- A manager's button `act`, from its canvas or the widget's card (whose button ids are the same).
  local function perform(cx, state, act)
    if state.busy then
      return
    end
    if string.sub(act, 1, 4) == "ios-" then
      ios.action(cx, state, act)
      return
    end
    if act == "refresh" then
      refresh(cx, state)
    elseif act == "frame" then
      choose_frame(cx, state)
    elseif not state.failed then
      if act == "create" then
        create(cx, state)
      elseif act == "configured" then
        mutate(cx, state, "create", {})
      elseif act == "pair" then
        start_pairing(cx, state)
      elseif act == "pair-back" then
        stop_pairing(state)
        refresh(cx, state)
      else
        local command, index = string.match(act, "^(%a+)%-(%d+)$")
        local waiting = command == "paircode" and state.pairing and state.pairing.devices[tonumber(index)]
        local device = command == "mirror" and state.devices and state.devices[tonumber(index)]
        local avd = index and state.avds and state.avds[tonumber(index)]
        if waiting then
          pair_with_code(cx, state, waiting)
        elseif device and device.state == "device" then
          show(cx, { name = device.name, serial = device.serial, physical = true }, state.pane, state.context)
        elseif avd and (command == "start" or command == "stop" or command == "delete" or command == "show") then
          selected(cx, state, command, avd)
        end
      end
    end
  end
  tern.on("canvas_action", function(event, cx)
    local state = entries[event.pane]
    if not state then
      return false
    end
    perform(cx, state, event.act)
    return true
  end)
  -- Offered to the widget bar (palette › Edit widgets…) as `elide/devices`; its card has the
  -- manager's per-device buttons.
  tern.chrome.widget("devices", {
    name = "Elide devices",
    description = "The device the next Elide run uses, on the platform of the last run, with start, stop and show for each device",
    icon = "smartphone",
    render = function()
      widget.wanted = true
      if widget.remote then
        return nil
      end
      return devices.view(snapshot(widget))
    end,
  })
  tern.on("widget_action", function(event, cx)
    if event.widget ~= "devices" then
      return false
    end
    if not local_host(cx) then
      return true
    end
    if event.act == "manager" then
      M.open(cx)
    else
      perform(cx, widget, event.act)
    end
    return true
  end)
  tern.on("pane_created", function(event, cx)
    launched(cx, event.pane)
    M.followed(cx, event.pane)
  end)
  tern.on("pane_closed", function(event, cx)
    if entries[event.pane] then
      stop_pairing(entries[event.pane])
      entries[event.pane].closed = true
      entries[event.pane] = nil
    end
    for id, display in displays do
      if display.pane == event.pane then
        displays[id] = nil
        tern.kv.set(displays_key(cx), displays)
        -- However the pane closed, an emulator it showed keeps running unless the user stops it.
        if display.ios then
          ios.closed(cx, display)
        elseif not display.physical and display.name then
          offer_stop(cx, display.name)
        end
      end
    end
    tern.kv.set(key(cx, event.pane), nil)
  end)
  local function restore(cx)
    displays = tern.kv.get(displays_key(cx)) or {}
    -- Before keys were per window, every window overwrote one shared record.
    tern.kv.set(DISPLAYS, nil)
    for _, canvas in cx.canvas:list() do
      local saved = canvas.owner == tern.plugin.id and tern.kv.get(key(cx, canvas.pane))
      if saved and not entries[canvas.pane] then
        saved.pane = canvas.pane
        entries[canvas.pane] = saved
        refresh(cx, saved)
      end
    end
    -- A saved pane id this window now uses for something else is no device pane.
    for id, display in displays do
      local info = cx.session:pane(display.pane)
      if info and not shows(info, display) then
        displays[id] = nil
      end
    end
    tern.kv.set(displays_key(cx), displays)
  end
  tern.on("window_start", restore)
  tern.timer(0, restore)
  pcall(tern.chrome.refresh)
end

return M
