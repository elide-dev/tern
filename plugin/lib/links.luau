-- Pure parser for `elide://` links (see docs/architecture.md, "elide:// links").
-- No `tern` calls: the window half checks the filesystem and acts on the result.
-- Kept to the subset Luau shares with Lua 5.4 so `tests/links.lua` runs under plain `lua`.

local M = {}

local MAX_URL = 8192
local MAX_NUMBER = 1000000000
local MAX_TOPIC = 128
local MAX_TARGET = 256
-- The source block's overlays an `elide://source` link may open it in.
local OVERLAYS = { none = true, coverage = true, debug = true, diagnostics = true }

-- Which query keys each action takes, and which it requires.
local ACTIONS = {
  source = { keys = { path = true, root = true, line = true, col = true, overlay = true }, required = { "path" } },
  debug = { keys = { root = true, path = true, line = true }, required = { "root", "path" } },
  tests = { keys = { root = true }, required = { "root" } },
  help = { keys = { topic = true }, required = { "topic" } },
  build = { keys = { root = true, target = true }, required = { "root", "target" } },
  toolchain = { keys = { root = true, tool = true }, required = { "root" } },
  tasks = { keys = { root = true }, required = { "root" } },
  project = { keys = { root = true, path = true }, required = { "root" } },
}

-- Decodes `%XX` escapes; nil for a malformed escape or a decoded control character.
-- `+` stays a literal plus: paths may contain one, and the contract percent-encodes spaces.
function M.decode(value)
  if string.find(value, "%%[^%x]") or string.find(value, "%%%x[^%x]") or string.find(value, "%%%x?$") then
    return nil
  end
  local decoded = string.gsub(value, "%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end)
  if string.find(decoded, "[%c]") then
    return nil
  end
  return decoded
end

-- An absolute path with no empty, `.` or `..` segments and no trailing slash, or nil.
function M.absolute(path)
  if type(path) ~= "string" or string.sub(path, 1, 1) ~= "/" or path == "/" then
    return nil
  end
  if string.sub(path, -1) == "/" then
    path = string.sub(path, 1, -2)
  end
  for segment in string.gmatch(string.sub(path, 2) .. "/", "([^/]*)/") do
    if segment == "" or segment == "." or segment == ".." then
      return nil
    end
  end
  return path
end

-- Whether `root` is exactly one of `roots`: a project this window detected itself. A link may
-- only name a root; that it holds an `elide.pkl` does not make it one the user is working in.
function M.known(root, roots)
  if type(root) ~= "string" then
    return false
  end
  for _, candidate in ipairs(roots) do
    if candidate == root then
      return true
    end
  end
  return false
end

-- Whether `path` lies strictly inside `root` (both already through `absolute`).
function M.within(path, root)
  return string.sub(path, 1, #root + 1) == root .. "/"
end

local function number(value)
  if not string.find(value, "^%d+$") then
    return nil
  end
  local n = tonumber(value)
  if not n or n < 1 or n > MAX_NUMBER then
    return nil
  end
  return n
end

-- Parses `elide://<action>?<query>` into `{ action, root?, path?, line?, col?, overlay?, topic?, target?, tool? }`.
-- Returns nil for any other scheme, an unknown action, a malformed or duplicate query
-- value, a non-absolute path, or a `path` outside the given `root`. Unknown keys are
-- ignored so later contract versions can add some. When `root` is absent, the caller
-- must still confine `path` to a detected project root.
function M.parse(url)
  if type(url) ~= "string" or #url > MAX_URL then
    return nil
  end
  local scheme, action, query = string.match(url, "^(%a[%w+.-]*)://(%a+)/?%?([^#]*)$")
  if not scheme or string.lower(scheme) ~= "elide" then
    return nil
  end
  local spec = ACTIONS[action]
  if not spec then
    return nil
  end
  local fields = {}
  for pair in string.gmatch(query .. "&", "([^&]*)&") do
    if pair ~= "" then
      local key, raw = string.match(pair, "^([^=]+)=(.*)$")
      if not key then
        return nil
      end
      local value = M.decode(raw)
      key = M.decode(key)
      if not key or not value then
        return nil
      end
      if spec.keys[key] then
        if fields[key] ~= nil then
          return nil
        end
        fields[key] = value
      end
    end
  end
  for _, key in ipairs(spec.required) do
    if fields[key] == nil or fields[key] == "" then
      return nil
    end
  end
  local result = { action = action }
  if fields.topic ~= nil then
    -- A help topic slug: lowercase ASCII letters, digits and inner hyphens.
    if #fields.topic > MAX_TOPIC or not string.find(fields.topic, "^[a-z0-9][a-z0-9%-]*$") then
      return nil
    end
    result.topic = fields.topic
  end
  if fields.target ~= nil then
    -- A build task: no whitespace, and no leading `-` the build would read as an option.
    if #fields.target > MAX_TARGET or not string.find(fields.target, "^[^%s%-][^%s]*$") then
      return nil
    end
    result.target = fields.target
  end
  if fields.tool ~= nil then
    -- A declared tool name: no leading `-` the command would read as an option.
    if #fields.tool > MAX_TARGET or not string.find(fields.tool, "^[%w][%w%._:/%-]*$") then
      return nil
    end
    result.tool = fields.tool
  end
  if fields.overlay ~= nil then
    if not OVERLAYS[fields.overlay] then
      return nil
    end
    result.overlay = fields.overlay
  end
  for _, key in ipairs({ "root", "path" }) do
    if fields[key] ~= nil then
      result[key] = M.absolute(fields[key])
      if not result[key] then
        return nil
      end
    end
  end
  for _, key in ipairs({ "line", "col" }) do
    if fields[key] ~= nil then
      result[key] = number(fields[key])
      if not result[key] then
        return nil
      end
    end
  end
  if result.col and not result.line then
    return nil
  end
  if result.root and result.path and not M.within(result.path, result.root) then
    return nil
  end
  return result
end

return M
