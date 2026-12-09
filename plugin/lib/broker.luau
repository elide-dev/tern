local M = {}

local function configuration()
  local ok, config = pcall(function()
    return tern.json.decode(tern.fs.read(tern.plugin.dir .. "/config.json", 65536))
  end)
  if ok and type(config) == "table" then
    return config
  end
  return nil
end

local function resolve(value)
  if string.sub(value, 1, 1) == "/" then
    return value
  end
  return tern.plugin.dir .. "/" .. value
end

-- The request schema this plugin speaks (`PROTOCOL` in crates/broker/src/main.rs).
local PROTOCOL = 2
-- Broker binaries whose protocol matched, by path, for this window's life.
local checked = {}

-- Calls `ready()` once the broker at `binary` speaks `PROTOCOL`, else `callback` with why. A
-- binary older than the check has no `protocol` command and fails it too.
local function check(binary, callback, ready)
  if checked[binary] then
    ready()
    return
  end
  local started, failure = pcall(function()
    tern.process.run({ binary, "protocol" }, { timeout_ms = 5000 }, function(result)
      local spoken = result.status == 0 and tonumber((string.gsub(result.stdout or "", "%s+", ""))) or nil
      if spoken == PROTOCOL then
        checked[binary] = true
        ready()
        return
      end
      callback(
        nil,
        "The Elide broker at "
          .. binary
          .. " speaks protocol "
          .. (spoken and tostring(spoken) or "0 (no protocol command)")
          .. "; this plugin needs "
          .. PROTOCOL
          .. ". Rebuild it with `make broker`.",
        false
      )
    end)
  end)
  if not started then
    callback(nil, tostring(failure), true)
  end
end

-- Hands the response envelope `text` to `callback(result, err, transport)`.
local function answer(text, callback)
  local parsed, response = pcall(tern.json.decode, text)
  if not parsed or type(response) ~= "table" then
    callback(nil, "Invalid broker response.", true)
  elseif not response.ok then
    callback(nil, response.error, response.transport == true)
  else
    callback(response.result, nil, false)
  end
end

local function run(binary, state, request, callback)
  local started, failure = pcall(function()
    tern.process.run({ binary, "request", state }, {
      stdin = tern.json.encode(request),
      timeout_ms = 20000,
    }, function(result)
      if result.status ~= 0 then
        callback(nil, result.stderr ~= "" and result.stderr or "Broker request failed or timed out.", true)
        return
      end
      answer(result.stdout, callback)
    end)
  end)
  if not started then
    callback(nil, tostring(failure), true)
  end
end

-- Follows `request` against `state` through one `broker watch` child, which asks every
-- `interval_ms`: `callback(result, err, transport, ended)` gets the first answer and then each one
-- that differs from the one before. A watch that could not start or whose child ended says so
-- once, with `ended` true, and nothing follows. No callback runs before this returns. The handle
-- has a timer's `cancel()`; `cancelled` says the watch is over.
local function follow(binary, state, request, interval_ms, callback)
  local watch = { cancelled = false }
  function watch:cancel()
    self.cancelled = true
    if self.child then
      self.child:kill()
    end
  end
  local function ended(_, err)
    tern.timer(0, function()
      if not watch.cancelled then
        watch.cancelled = true
        callback(nil, err, true, true)
      end
    end)
  end
  check(binary, ended, function()
    if watch.cancelled then
      return
    end
    local started, child = pcall(tern.process.spawn, { binary, "watch", state, tostring(interval_ms) }, {
      stdout = function(line)
        if not watch.cancelled then
          answer(line, callback)
        end
      end,
      exit = function(result)
        ended(nil, result.stderr ~= "" and result.stderr or "The broker watch ended.")
      end,
    })
    if not started then
      ended(nil, tostring(child))
      return
    end
    watch.child = child
    -- The child reads one request line and watches until its stdin closes.
    pcall(child.write, child, tern.json.encode(request) .. "\n")
  end)
  return watch
end

-- Runs one broker request against `state`; `callback(result, err, transport)` where `transport`
-- is true when no response envelope arrived (the request may or may not have run).
local function send(binary, state, request, callback)
  check(binary, callback, function()
    run(binary, state, request, callback)
  end)
end

function M.request(request, callback)
  local config = configuration()
  if not config or type(config.sdk) ~= "string" then
    callback(nil, "Configure plugin/config.json with the extracted Elide SDK directory.")
    return
  end
  if request.op == "open" then
    request.sdk = config.sdk
  end
  send(
    resolve(config.broker or "../dist/elide-tern-broker"),
    config.state or (tern.plugin.data .. "/broker"),
    request,
    callback
  )
end

-- The broker binary and state directory of the shared project operations (docs/protocol.md): the
-- state the native project, debug and agent surfaces use, so attachments see one test and debug
-- session per project. Nil without a configuration.
local function project_broker()
  local config = configuration()
  if not config then
    return nil
  end
  return resolve(config.broker or "../dist/elide-tern-broker"),
    config.project_state or (config.state and (config.state .. "-projects")) or (tern.plugin.data .. "/projects"),
    config
end

local UNCONFIGURED = "Configure plugin/config.json before attaching to a project."

-- One shared project operation. `project_attach` gets the configured runtime filled in.
function M.project(request, callback)
  local binary, state, config = project_broker()
  if not binary then
    callback(nil, UNCONFIGURED, false)
    return
  end
  if request.op == "project_attach" then
    local runtime = config.runtime or "elide"
    if string.find(runtime, "/") then
      runtime = resolve(runtime)
    end
    request.runtime = runtime
  end
  send(binary, state, request, callback)
end

-- Follows a shared project read (`follow`): its answer now and whenever it changes.
function M.watch(request, interval_ms, callback)
  local binary, state = project_broker()
  if not binary then
    local watch = { cancelled = false, cancel = function() end }
    tern.timer(0, function()
      watch.cancelled = true
      callback(nil, UNCONFIGURED, false, true)
    end)
    return watch
  end
  return follow(binary, state, request, interval_ms, callback)
end

-- `check(binary, callback, ready)`: for other clients of the broker binary (agents.luau).
M.check = check

return M
