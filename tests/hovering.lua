-- Unit tests for plugin/lib/hovering.luau, the window half of paused locals on hover.
-- Run: lua tests/hovering.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."

local failures = 0
local function check(name, ok, detail)
  if not ok then
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

local TEXT = "function sum(items) {\n  let total = 0;\n  debugger;\n  return total;\n}\n"

-- A fake `tern`: one `editor_hover` handler, files from `disk`, timers that never fire.
local handler
local disk
_G.tern = {
  on = function(event, callback)
    assert(event == "editor_hover")
    handler = callback
  end,
  now = function()
    return 0
  end,
  timer = function() end,
  fs = {
    read = function(path)
      return disk[path] or error("missing " .. path)
    end,
  },
}

-- A fake broker: requests are recorded and answered from `replies[op]`, a function of the request
-- returning `(result, err)`.
local requests
local replies
local broker = {
  project = function(request, callback)
    table.insert(requests, request)
    local reply = replies[request.op]
    if reply then callback(reply(request)) else callback(nil) end
  end,
  watch = function()
    error("hovering must not watch")
  end,
}

function require(name)
  local module = string.match(name, "^%./(.+)$")
  if module == "broker" then
    return broker
  elseif module == "links" then
    return {
      within = function(path, root)
        return string.sub(path, 1, #root + 1) == root .. "/"
      end,
    }
  end
  return dofile(here .. "/../plugin/lib/" .. module .. ".luau")
end

local function stopped()
  return {
    debug = {
      state = "stopped",
      stop_epoch = 2,
      selected_frame = 1,
      locals = {
        stop_epoch = 2,
        frame = 1,
        path = "/p/a.mjs",
        line = 3,
        variables = { { name = "total", value = "0", type_name = "number", scope = "Local", start_line = 1, end_line = 5 } },
      },
    },
  }
end

local function fresh()
  requests = {}
  disk = { ["/p/a.mjs"] = TEXT }
  replies = {
    project_attach = function()
      return "binding"
    end,
    project_snapshot = function()
      return { root = "/p" }
    end,
    project_detach = function()
      return true
    end,
    project_debug_snapshot = function()
      return stopped()
    end,
  }
  handler = nil
  dofile(here .. "/../plugin/lib/hovering.luau").install({
    roots = function()
      return { "/p" }
    end,
  })
end

local cx = {
  hosts = {
    list = function()
      return { { name = "laptop", kind = "local" }, { name = "box", kind = "remote" } }
    end,
  },
}

-- A hover on `total` in `return total;`, with the editor holding `text`.
local function hover_event(text, host)
  local ev = { host = host or "laptop", path = "/p/a.mjs", word = "total", position = { line = 3, character = 9 } }
  ev.range = { start = { line = 3, character = 9 } }
  function ev:read()
    return text or TEXT
  end
  function ev:reply(markdown)
    self.replied = markdown
  end
  return ev
end

local function ops()
  local list = {}
  for _, request in ipairs(requests) do
    table.insert(list, request.op)
  end
  return table.concat(list, ",")
end

-- (a) The first hover attaches, reads one snapshot and answers with the value.
fresh()
local ev = hover_event()
handler(ev, cx)
check("first hover ops", ops() == "project_attach,project_snapshot,project_debug_snapshot", ops())
check("first hover reply", ev.replied and string.find(ev.replied, "\n0\n", 1, true), ev.replied)
check("snapshot is compact", requests[3].compact == true and requests[3].binding == "binding")

-- (b) A second hover reads one more snapshot, without attaching again.
requests = {}
ev = hover_event()
handler(ev, cx)
check("second hover ops", ops() == "project_debug_snapshot", ops())
check("second hover reply", ev.replied ~= nil)

-- (c) A running target gets no reply.
replies.project_debug_snapshot = function()
  local snap = stopped()
  snap.debug.state = "running"
  return snap
end
ev = hover_event()
handler(ev, cx)
check("running", ev.replied == nil, ev.replied)

-- No debug target (a null snapshot) gets no reply and keeps the session.
replies.project_debug_snapshot = function()
  return nil
end
requests = {}
ev = hover_event()
handler(ev, cx)
check("no target", ev.replied == nil and ops() == "project_debug_snapshot", ops())

-- (d) Unsaved editor text gets no reply.
replies.project_debug_snapshot = function()
  return stopped()
end
ev = hover_event(TEXT .. "x")
handler(ev, cx)
check("unsaved", ev.replied == nil, ev.replied)

-- (e) A hover on a remote host reaches no broker.
requests = {}
ev = hover_event(nil, "box")
handler(ev, cx)
check("remote host", #requests == 0 and ev.replied == nil, ops())

-- (f) A failed snapshot read detaches; the next hover attaches again.
replies.project_debug_snapshot = function()
  return nil, "Unknown project binding"
end
requests = {}
ev = hover_event()
handler(ev, cx)
check("failure detaches", ops() == "project_debug_snapshot,project_detach", ops())
replies.project_debug_snapshot = function()
  return stopped()
end
requests = {}
ev = hover_event()
handler(ev, cx)
check("reattach", ops() == "project_attach,project_snapshot,project_debug_snapshot", ops())
check("reattach reply", ev.replied ~= nil)

-- Hovers during the attach wait for it, newest four kept.
fresh()
local attach
replies.project_attach = function()
  return nil
end
broker.project = function(request, callback)
  table.insert(requests, request)
  if request.op == "project_attach" then
    attach = callback
    return
  end
  local reply = replies[request.op]
  if reply then callback(reply(request)) else callback(nil) end
end
local queued = {}
for index = 1, 5 do
  queued[index] = hover_event()
  handler(queued[index], cx)
end
check("queued until attached", ops() == "project_attach", ops())
attach("binding")
check("oldest dropped", queued[1].replied == nil)
for index = 2, 5 do
  check("queued answered " .. index, queued[index].replied ~= nil)
end

if failures > 0 then
  print("FAIL " .. failures .. " hovering case(s)")
  os.exit(1)
end
print("PASS hovering")
