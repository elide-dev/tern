-- Paused locals on hover, window half: while a project's debug target is paused, hovering a local
-- in a native editor shows its value for the selected frame. Each hover reads one fresh debug
-- snapshot; it never sends debug requests, so it cannot run getters or take control. Hovers on
-- other files, remote hosts or unsaved text get no reply and the language server's card shows.
local broker = require("./broker")
local hover = require("./hover")
local links = require("./links")
local source = require("./source")

local M = {}

local IDLE_MS = 120000
local SWEEP_MS = 30000
-- Hovers waiting for a session to attach, newest kept.
local PENDING = 4

-- Per project root: `{ binding, canonical, pending, touched }`.
local sessions = {}
local sweeping = false

local function forget(root)
  local session = sessions[root]
  sessions[root] = nil
  if session and session.binding then
    broker.project({ op = "project_detach", binding = session.binding }, function() end)
  end
end

local function answer(root, session, ev)
  broker.project({ op = "project_debug_snapshot", binding = session.binding, compact = true }, function(snap, err)
    if err then
      -- An expired binding or a broker failure: the next hover attaches again.
      if sessions[root] == session then
        forget(root)
      end
      return
    end
    local text = ev:read()
    local ok, disk = pcall(tern.fs.read, ev.path, source.MAX_BYTES + 1)
    if not ok then
      return
    end
    local card = hover.resolve(snap, {
      path = ev.path,
      word = ev.word,
      line = ev.position.line,
      character = ev.range.start.character,
      language = source.lang(ev.path),
    }, text, disk, root, session.canonical)
    if card then
      ev:reply(card)
    end
  end)
end

-- Closes sessions nobody hovered for IDLE_MS.
local function sweep()
  if sweeping then
    return
  end
  sweeping = true
  tern.timer(SWEEP_MS, function()
    sweeping = false
    for root, session in pairs(sessions) do
      if tern.now() - session.touched > IDLE_MS then
        forget(root)
      end
    end
    if next(sessions) then
      sweep()
    end
  end)
end

local function start(root)
  local session = { pending = {}, touched = tern.now() }
  sessions[root] = session
  local function failed()
    if sessions[root] == session then
      forget(root)
    end
  end
  broker.project({ op = "project_attach", root = root }, function(binding)
    if sessions[root] ~= session or not binding then
      failed()
      return
    end
    broker.project({ op = "project_snapshot", binding = binding }, function(snapshot)
      if sessions[root] ~= session or type(snapshot) ~= "table" then
        session.binding = binding
        failed()
        return
      end
      session.binding = binding
      session.canonical = snapshot.root
      local pending = session.pending
      session.pending = nil
      for _, ev in ipairs(pending) do
        answer(root, session, ev)
      end
    end)
  end)
  sweep()
  return session
end

-- The project root containing `path` (the longest detected one), or nil.
local function root_of(path, project)
  local best
  for _, root in ipairs(project.roots()) do
    if links.within(path, root) and (not best or #root > #best) then
      best = root
    end
  end
  return best
end

-- Whether the hover's host (by name) is a local one.
local function local_host(cx, name)
  for _, host in ipairs(cx.hosts:list()) do
    if host.name == name then
      return host.kind == "local"
    end
  end
  return false
end

function M.install(project)
  pcall(tern.on, "editor_hover", function(ev, cx)
    if ev.word == "" or not source.debuggable(ev.path) or not local_host(cx, ev.host) then
      return
    end
    local root = root_of(ev.path, project)
    if not root then
      return
    end
    local session = sessions[root] or start(root)
    session.touched = tern.now()
    if not session.pending then
      answer(root, session, ev)
      return
    end
    table.insert(session.pending, ev)
    if #session.pending > PENDING then
      table.remove(session.pending, 1)
    end
  end)
end

return M
