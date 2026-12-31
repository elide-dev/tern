-- Settings and helper paths. A checkout or test harness keeps `config.json` in the plugin
-- directory; an installed copy has none there (an install replaces that directory), so the
-- user's file lives in the data folder, which installs and removals keep.
local M = {}

M.user_file = tern.plugin.data .. "/config.json"

-- An absolute path as is; a relative one from the plugin directory.
function M.path(value)
  if string.sub(value, 1, 1) == "/" then
    return value
  end
  return tern.plugin.dir .. "/" .. value
end

-- The settings: the plugin directory's file when there is one, else the data folder's, else
-- none. A file that is present but not a JSON object gives nil and its path.
function M.load()
  for _, file in ipairs({ tern.plugin.dir .. "/config.json", M.user_file }) do
    if tern.fs.exists(file) then
      local ok, config = pcall(function()
        return tern.json.decode(tern.fs.read(file, 65536))
      end)
      if ok and type(config) == "table" then
        return config
      end
      return nil, file
    end
  end
  return {}
end

-- The `elide-tern-<name>` helper: the `name` setting, else the installed package's `bin/`,
-- else a checkout's `dist/`.
function M.helper(config, name)
  if type(config[name]) == "string" then
    return M.path(config[name])
  end
  local packaged = tern.plugin.dir .. "/bin/elide-tern-" .. name
  if tern.fs.exists(packaged) then
    return packaged
  end
  return tern.plugin.dir .. "/../dist/elide-tern-" .. name
end

function M.runtime(config)
  local runtime = config.runtime or "elide"
  if string.find(runtime, "/") then
    return M.path(runtime)
  end
  return runtime
end

-- Bundled helpers are scripts; explicit overrides are independent executables. Elide hosts a
-- script run in a Tern pane on its Run page, where a display cannot draw: ELIDE_SURFACE (which
-- older runtimes know as ELIDE_TERN_SURFACE) turns that off.
function M.mobile(config, name, ...)
  local file = M.helper(config, name)
  if type(config[name]) == "string" then
    return { file, ... }
  end
  return {
    "/usr/bin/env",
    "ELIDE_SURFACE=off",
    "ELIDE_TERN_SURFACE=off",
    M.runtime(config),
    "--ignore-version",
    "--no-env",
    "--no-properties",
    file,
    ...,
  }
end

return M
