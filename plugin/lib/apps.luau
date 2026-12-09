-- The applications `elide run` can start in a project, and the picker for a project with several.
-- Elide never guesses between them ("Choose one with: elide run <application>"). It reads them
-- from the targets its build registers, which `elide build --inspect` lists by key:
-- `android-run-<a>` and `ios-run-<a>`, as `<project>:<key>` for every member once the project is
-- in a workspace. Kept to the subset Luau shares with Lua 5.4 so `tests/apps.lua` runs under plain
-- `lua`.

local M = {}

-- Per platform: the prefix of an application's run target, and the words that follow it in the
-- targets running the same application on one kind of device (`android-run-emulator-<a>`).
local PLATFORMS = {
  { name = "android", title = "Android", prefix = "android-run-", variants = { "device-", "emulator-" } },
  { name = "ios", title = "iOS", prefix = "ios-run-", variants = { "simulator-" } },
}

-- The applications in the listing `ELIDE_INSPECT_TASK_KEYS=1 elide build --inspect` prints, in its
-- order: `{ project?, artifact, platform, title, test? }`, `project` being the workspace member
-- that registers it. `test` marks a test APK: one with a device-test target of its own
-- (`android-test-<a>`). An application whose `src/androidTest` is tested has that target too, but
-- beside the target of the test APK built for it (`<a>-androidTest`).
function M.parse(listing)
  local keys, order = {}, {}
  for line in string.gmatch(listing, "[^\n]+") do
    -- A target's line: its key after two spaces, then its description. Options sit deeper.
    local key = string.match(line, "^  ([^%s]+)")
    if key and not keys[key] then
      keys[key] = true
      table.insert(order, key)
    end
  end
  local apps = {}
  for _, key in ipairs(order) do
    local project, name = string.match(key, "^(.+):([^:]+)$")
    name = name or key
    local scope = project and (project .. ":") or ""
    for _, platform in ipairs(PLATFORMS) do
      if string.sub(name, 1, #platform.prefix) == platform.prefix then
        local artifact = string.sub(name, #platform.prefix + 1)
        -- `android-run-device-shop` is `shop` on a device, not an application `device-shop`.
        local variant = false
        for _, word in ipairs(platform.variants) do
          if string.sub(artifact, 1, #word) == word then
            variant = variant or keys[scope .. platform.prefix .. string.sub(artifact, #word + 1)] == true
          end
        end
        if artifact ~= "" and not variant then
          local test = platform.name == "android"
            and keys[scope .. "android-test-" .. artifact] == true
            and not keys[scope .. artifact .. "-androidTest"]
          table.insert(apps, {
            project = project,
            artifact = artifact,
            platform = platform.name,
            title = platform.title,
            test = test or nil,
          })
        end
      end
    end
  end
  return apps
end

-- The applications of `apps` an `elide run` in the project `info` describes (the document of
-- `elide project info --format=json`; nil for a project outside a workspace) chooses between: a
-- project's own, without its test APKs when it has an Android application that is not one, which
-- is what their tests run against. None at a workspace root, where Elide chooses the project to
-- run first.
function M.own(apps, info)
  local member = type(info) == "table" and type(info.workspace) == "table" and info.name or nil
  local own, runnable = {}, false
  for _, app in ipairs(apps) do
    if not app.project or app.project == member then
      table.insert(own, app)
      runnable = runnable or (app.platform == "android" and not app.test)
    end
  end
  if not runnable then
    return own
  end
  local candidates = {}
  for _, app in ipairs(own) do
    if not app.test then
      table.insert(candidates, app)
    end
  end
  return candidates
end

-- Asks which application of the project at `root` a Run starts, when `elide run` there would
-- refuse to choose. Calls `done(cx, app)` once: the chosen `{ artifact, platform }`, nil when
-- there is nothing to choose (Elide's own choice stands), false when the user dismissed the
-- picker. The application chosen last in the project is offered first.
function M.choose(cx, runtime, root, done)
  -- A cheap filter, so a project without Android or iOS starts no process before its Run.
  local read, manifest = pcall(tern.fs.read, root .. "/elide.pkl", 1048576)
  local text = read and string.lower(manifest) or ""
  if not (string.find(text, "android", 1, true) or string.find(text, "ios", 1, true)) then
    done(cx, nil)
    return
  end
  -- Runs `elide <arguments>` in the project; `callback(current, stdout)` gets nil when it failed.
  local function elide(arguments, env, callback)
    local argv = { runtime, "--ignore-version", "--no-color" }
    for _, argument in ipairs(arguments) do
      table.insert(argv, argument)
    end
    local started = pcall(
      tern.process.run,
      argv,
      { cwd = root, env = env, timeout_ms = 60000 },
      function(result, current)
        if current then
          callback(current, result.status == 0 and result.stdout or nil)
        end
      end
    )
    if not started then
      callback(cx, nil)
    end
  end
  local function pick(current, apps)
    if #apps < 2 then
      done(current, nil)
      return
    end
    local remembered = "run-app:" .. root
    local last = tern.kv.get(remembered)
    local items = {}
    for _, app in ipairs(apps) do
      local item = { label = app.artifact, detail = app.title, app = app, current = app.artifact == last }
      table.insert(items, item.current and 1 or (#items + 1), item)
    end
    current
      :pick({ placeholder = "Run which app?", icon = "smartphone", action = "run", items = items })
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
        tern.kv.set(remembered, item.app.artifact)
        done(fresh, item.app)
      end)
  end
  elide({ "build", "--inspect" }, { ELIDE_INSPECT_TASK_KEYS = "1" }, function(current, listing)
    local apps = M.parse(listing or "")
    local member = false
    for _, app in ipairs(apps) do
      member = member or app.project ~= nil
    end
    if #apps < 2 or not member then
      pick(current, M.own(apps, nil))
      return
    end
    elide({ "project", "info", "--format=json" }, nil, function(fresh, document)
      local decoded, info = pcall(tern.json.decode, document or "")
      pick(fresh, M.own(apps, decoded and info or nil))
    end)
  end)
end

return M
