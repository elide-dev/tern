-- The project `elide run` starts at a workspace root, and the picker for a root with several.
-- Elide never guesses between them ("Choose one with: elide run <project>"). The rule here is
-- Elide's own, read from the manifests `elide project export` evaluates: a library, which has
-- nothing to start, is never offered. The pure part is kept to the subset Luau shares with Lua
-- 5.4 so `tests/members.lua` runs under plain `lua`.

local M = {}

local function has(manifest, kind)
  for _, artifact in pairs(type(manifest.artifacts) == "table" and manifest.artifacts or {}) do
    if type(artifact) == "table" and artifact["@type"] == kind then
      return true
    end
  end
  return false
end

local function block(manifest, name)
  return type(manifest[name]) == "table"
end

-- What `elide run` starts in the project with `manifest`, as a word for the picker; nil when the
-- project has nothing to run: an entrypoint, a JVM main class, an Android APK or an iOS app.
function M.runnable(manifest)
  if type(manifest.entrypoint) == "table" and #manifest.entrypoint > 0 then
    return "Script"
  elseif block(manifest, "jvm") and type(manifest.jvm.main) == "string" then
    return "JVM"
  elseif block(manifest, "android") and has(manifest, "elide.android.AndroidApk") then
    return "Android"
  elseif block(manifest, "ios") and has(manifest, "elide.ios.IosApp") then
    return "iOS"
  end
  return nil
end

local function directory(path)
  return (string.gsub(string.gsub(path, "^%./", ""), "/+$", ""))
end

-- What a bare `elide run` at a workspace root starts. `manifest` is the root's; `members` are its
-- members in declaration order, `{ directory, manifest }`; `is_file(entry)` says whether the
-- root's entrypoint is a file there. Returns "root" (the root runs itself, or nothing can run), a
-- member (the one Elide takes), or the list of runnable members Elide refuses to choose between.
function M.default(manifest, members, is_file)
  local entry = type(manifest.entrypoint) == "table" and manifest.entrypoint[1] or nil
  if type(entry) == "string" then
    if is_file(entry) then
      return "root"
    end
    for _, member in ipairs(members) do
      if member.manifest.name == entry or directory(member.directory) == directory(entry) then
        return member
      end
    end
    return "root"
  end
  if
    (block(manifest, "jvm") and type(manifest.jvm.main) == "string")
    or block(manifest, "android")
    or block(manifest, "ios")
  then
    return "root"
  end
  local runnable = {}
  for _, member in ipairs(members) do
    member.kind = M.runnable(member.manifest)
    if member.kind then
      table.insert(runnable, member)
    end
  end
  if #runnable == 0 then
    return "root"
  elseif #runnable == 1 then
    return runnable[1]
  end
  return runnable
end

-- Resolves the project a Run at `root` starts. Calls `done(cx, project)` once: `{ root, android }`
-- (the project's directory, and whether it declares `android`), nil when `root` is not a
-- workspace root whose manifests could be read (the caller runs `root` as it always did), false
-- when the user dismissed the picker. A root with several runnable members asks which one, the
-- last one chosen first.
function M.choose(cx, runtime, root, done)
  -- A cheap filter, so a project that is no workspace starts no process before its Run.
  local read, text = pcall(tern.fs.read, root .. "/elide.pkl", 1048576)
  if not read or not string.find(text, "workspace", 1, true) then
    done(cx, nil)
    return
  end
  -- The manifest Elide evaluates in `directory`; `callback(current, manifest)` gets nil on failure.
  local function export(directory, callback)
    local started = pcall(
      tern.process.run,
      { runtime, "--ignore-version", "--no-color", "project", "export" },
      { cwd = directory, timeout_ms = 60000 },
      function(result, current)
        if current then
          local decoded, manifest = pcall(tern.json.decode, result.status == 0 and result.stdout or "")
          callback(current, decoded and type(manifest) == "table" and manifest or nil)
        end
      end
    )
    if not started then
      callback(cx, nil)
    end
  end
  local function project(member)
    return { root = member.root, android = block(member.manifest, "android") }
  end
  local function settle(current, manifest, members)
    local choice = M.default(manifest, members, function(entry)
      local path = root .. "/" .. entry
      -- A directory lists; a file does not.
      return tern.fs.exists(path) and not pcall(tern.fs.list, path)
    end)
    if choice == "root" then
      done(current, { root = root, android = block(manifest, "android") })
      return
    elseif choice.manifest then
      done(current, project(choice))
      return
    end
    local remembered = "run-project:" .. root
    local last = tern.kv.get(remembered)
    local items = {}
    for _, member in ipairs(choice) do
      local name = type(member.manifest.name) == "string" and member.manifest.name or member.directory
      local item = { label = name, detail = member.kind, member = member, current = member.root == last }
      table.insert(items, item.current and 1 or (#items + 1), item)
    end
    current
      :pick({ placeholder = "Run which project?", icon = "run", action = "run", items = items })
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
        tern.kv.set(remembered, item.member.root)
        done(fresh, project(item.member))
      end)
  end
  export(root, function(current, manifest)
    local listed = manifest and type(manifest.workspace) == "table" and manifest.workspace.members
    if type(listed) ~= "table" or #listed == 0 then
      done(current, nil)
      return
    end
    -- Every member's manifest, kept in declaration order whatever order they arrive in.
    local members, pending = {}, #listed
    for index, path in ipairs(listed) do
      local member_root = string.sub(path, 1, 1) == "/" and path or (root .. "/" .. directory(path))
      export(member_root, function(fresh, member)
        members[index] = member and { directory = path, root = member_root, manifest = member } or false
        pending = pending - 1
        if pending == 0 then
          local known = {}
          for _, entry in ipairs(members) do
            if entry then
              table.insert(known, entry)
            end
          end
          settle(fresh, manifest, known)
        end
      end)
    end
  end)
end

return M
