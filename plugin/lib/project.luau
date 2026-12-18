local source = require("./source")
local records = {}
-- The last `elide test|build|run|install` each pane finished, with the project it ran in, for the
-- status line.
local results = {}
local local_host = false
local M = {}
-- How long an answered probe stands for detection nobody asked for (focus and cwd changes).
local FRESH_MS = 30000

function M.context(cx)
  local_host = cx.hosts:current().kind == "local"
  if not local_host then
    return nil
  end
  local id = cx.session:focused()
  local pane = id and cx.session:pane(id)
  if not pane then
    return nil
  end
  local path = pane.cwd
  if pane.kind == "file" then
    local read = cx.session:read(id)
    if type(read) == "table" and read.path then
      path = read.path
    end
  end
  if not path or path == "" then
    return nil
  end
  return { pane = id, path = path }
end

function M.current(cx)
  local context = M.context(cx)
  local record = context and records[context.pane]
  return record and record.path == context.path and record.project or nil
end

function M.cached(cx)
  local record = records[cx.session:focused()]
  return local_host and record and record.project or nil
end

-- Asks the broker which project `context.path` lies in. Detection nobody asked for (no `callback`)
-- skips a path whose probe runs, or was answered under `FRESH_MS` ago (`recheck`: unless the answer
-- was "no project"), so focus and shell activity do not spawn a process each time.
function M.probe(context, broker, callback, recheck)
  local previous = records[context.pane]
  if previous and previous.path == context.path and not callback then
    local fresh = previous.answered and tern.now() - previous.answered < FRESH_MS
    if previous.pending or (fresh and not (recheck and not previous.project)) then
      return
    end
  end
  local record = {
    path = context.path,
    pending = true,
    project = previous and previous.path == context.path and previous.project or nil,
  }
  records[context.pane] = record
  local ok = pcall(function()
    tern.process.run({ broker, "project-root", context.path }, { timeout_ms = 2000 }, function(result, cx)
      if records[context.pane] ~= record then
        return
      end
      record.pending = false
      record.answered = tern.now()
      record.project = nil
      if result.status == 0 then
        local decoded, project = pcall(tern.json.decode, result.stdout)
        if decoded and type(project) == "table" and type(project.root) == "string" then
          record.project = project
        end
      end
      tern.chrome.refresh()
      if callback and cx then
        callback(record.project, cx)
      end
    end)
  end)
  if not ok then
    records[context.pane] = nil
  end
end

function M.remove(pane)
  records[pane] = nil
  results[pane] = nil
end

-- Roots of every project detected so far in this window, without duplicates.
function M.roots()
  local roots, seen = {}, {}
  for _, record in records do
    local root = record.project and record.project.root
    if root and not seen[root] then
      seen[root] = true
      table.insert(roots, root)
    end
  end
  return roots
end

-- Records how an `elide <command>` line ended in `pane`, in the project the pane is in; the
-- caller refreshes the chrome. `detail`, when given, follows the outcome after a middle dot
-- ("Build failed · 3 errors"); `success`, when given, names a success in place of the
-- command's usual word ("Up to date" for an install that fetched nothing); `trace` is the build
-- profile the run exported. A nil `command` forgets the last outcome: the line's end said nothing
-- about it.
function M.finished(pane, command, status, detail, success, trace)
  results[pane] = if command
    then {
      command = command,
      status = status,
      detail = detail,
      success = success,
      trace = trace,
      root = M.root_of(pane),
    }
    else nil
end

-- The build profile of the last outcome in `pane`, or nil.
function M.trace(pane)
  local result = results[pane]
  return result and result.trace or nil
end

-- The root of the project detected for `pane`, or nil.
function M.root_of(pane)
  local record = records[pane]
  return record and record.project and record.project.root or nil
end

local OUTCOMES = {
  test = {
    ok = "Tests passed",
    failed = "Tests failed",
    interrupted = "Tests interrupted",
    command = "plugin.elide.project_tests",
  },
  build = { ok = "Built", failed = "Build failed", interrupted = "Build interrupted", command = "plugin.elide.project" },
  run = { ok = "Ran", failed = "Run failed", interrupted = "Run interrupted", command = "plugin.elide.project" },
  install = {
    ok = "Installed",
    failed = "Install failed",
    interrupted = "Install interrupted",
    command = "plugin.elide.project",
  },
  toolchain = {
    ok = "Toolchains ready",
    failed = "Toolchain install failed",
    interrupted = "Toolchain install interrupted",
    command = "plugin.elide.project",
  },
}

-- The last outcome in `pane`, when it ran in project `root`: after a `cd` into another project
-- the bar does not show the old project's outcome under the new one's name.
local function outcome(pane, root)
  local result = results[pane]
  local labels = result and result.root == root and OUTCOMES[result.command]
  if not labels then
    return nil
  end
  -- Statuses from 128 up are signals (an interrupt, a kill): neither a pass nor a failure.
  if result.status >= 128 then
    return { text = labels.interrupted, icon = "slash-circle", tone = "muted", command = labels.command }
  end
  local ok = result.status == 0
  local text = if ok then result.success or labels.ok else labels.failed
  if result.detail then
    text ..= " · " .. result.detail
  end
  return {
    text = text,
    icon = if ok then "check" else "x-circle",
    tone = if ok then "ok" else "error",
    command = labels.command,
  }
end

function M.status(pane)
  local record = records[pane.pane]
  if local_host and record and record.project then
    local segments = {
      { text = record.project.name or "Project", icon = "folder", command = "plugin.elide.project" },
      { text = "Workspace", icon = "folder", command = "plugin.elide.workspace" },
    }
    local last = outcome(pane.pane, record.project.root)
    if last then
      table.insert(segments, last)
      if results[pane.pane].trace then
        table.insert(segments, { text = "Build profile", icon = "flame", command = "plugin.elide.open_profile" })
      end
    end
    return segments
  end
  return nil
end

-- What the button beside the last outcome says: it runs the command again.
local AGAIN = {
  test = "Run again",
  build = "Rebuild",
  run = "Run again",
  install = "Install again",
  toolchain = "Install again",
}

-- The widget bar's project widget for the focused `pane`: the project's name, marked with how
-- the last `elide` command there ended, over a card with the project, that outcome and what to
-- start next. Each button's `id` names what `widget_action` in window.luau runs.
function M.widget(pane)
  local record = pane and records[pane.pane]
  local project = local_host and record and record.project
  if not project then
    return nil
  end
  local name = project.name or "Project"
  local rows = {
    {
      id = "project",
      label = "Project",
      text = name,
      href = source.file_url(project.root .. "/elide.pkl"),
      actions = { { id = "workspace", label = "Workspace" }, { id = "menu", label = "Actions…" } },
    },
  }
  local last = outcome(pane.pane, project.root)
  if last then
    local command = results[pane.pane].command
    table.insert(rows, {
      id = "last",
      label = "Last",
      text = last.text,
      tone = last.tone,
      actions = { { id = command, label = AGAIN[command] } },
    })
    local trace = results[pane.pane].trace
    if trace then
      table.insert(rows, {
        id = "profile",
        label = "Profile",
        text = string.match(trace, "([^/]+)$") or trace,
        href = source.file_url(trace),
        actions = { { id = "profile", label = "Open build profile" }, { id = "copy-profile", label = "Copy path" } },
      })
    end
  end
  table.insert(rows, {
    id = "start",
    label = "Start",
    text = "",
    actions = { { id = "build", label = "Build" }, { id = "test", label = "Test" }, { id = "run", label = "Run" } },
  })
  return { text = name, icon = last and last.icon, tone = last and last.tone, card = rows }
end

-- Names a tab after the project its focused pane sits in; names the user gave win.
function M.tab_title(tab)
  if tab.name or not local_host then
    return nil
  end
  local record = records[tab.pane]
  local root = record and record.project and record.project.root
  if not root then
    return nil
  end
  local cwd = tab.cwd or ""
  if cwd ~= "" and cwd ~= root and string.sub(cwd, 1, #root + 1) ~= root .. "/" then
    return nil
  end
  return record.project.name or string.match(root, "([^/]+)$")
end

return M
