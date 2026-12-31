-- Unit tests for plugin/lib/config.luau, where settings and helpers are found in a checkout and
-- in an installed package. Run: lua tests/config.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."

local failures = 0
local function check(what, got, want)
  if got ~= want then
    failures = failures + 1
    print(string.format("FAIL %s: got %s; want %s", what, tostring(got), tostring(want)))
  end
end

-- A fake `tern` over `files` (path → text); `decode` answers from `texts` (text → value) and
-- raises for any other text, as a JSON syntax error does.
local files, texts
_G.tern = {
  plugin = { dir = "/plugin", data = "/data" },
  fs = {
    exists = function(file)
      return files[file] ~= nil
    end,
    read = function(file)
      return assert(files[file], file)
    end,
  },
  json = {
    decode = function(text)
      local value = texts[text]
      if value == nil then
        error("invalid JSON: " .. text)
      end
      return value
    end,
  },
}

local function load(present, decoded)
  files, texts = present or {}, decoded or {}
  return dofile(here .. "/../plugin/lib/config.luau")
end

-- Neither file nor packaged helper: no settings, and a checkout's `dist/`.
local config = load()
local settings = config.load()
check("no files give settings", type(settings), "table")
check("no files give no settings", next(settings), nil)
check("checkout helper", config.helper({}, "broker"), "/plugin/../dist/elide-tern-broker")

-- An installed package's helper.
config = load({ ["/plugin/bin/elide-tern-broker"] = "" })
check("packaged helper", config.helper({}, "broker"), "/plugin/bin/elide-tern-broker")
check("another packaged helper is not assumed", config.helper({}, "ios"), "/plugin/../dist/elide-tern-ios")

-- A setting wins over both, relative to the plugin directory unless absolute.
check("relative setting", config.helper({ broker = "../x/b" }, "broker"), "/plugin/../x/b")
check("absolute setting", config.helper({ broker = "/opt/b" }, "broker"), "/opt/b")

config = load({ ["/plugin/bin/elide-tern-android"] = "" })
local command = config.mobile({ runtime = "../My SDK/elide" }, "android", "start", "--held", "--name", "My Device")
check("packaged Android uses the selected runtime and distinct arguments", table.concat(command, "|"),
  "/usr/bin/env|ELIDE_SURFACE=off|ELIDE_TERN_SURFACE=off|/plugin/../My SDK/elide|--ignore-version|--no-env|--no-properties|/plugin/bin/elide-tern-android|start|--held|--name|My Device")
check("checkout iOS uses Elide", table.concat(config.mobile({}, "ios", "list", "--json"), "|"),
  "/usr/bin/env|ELIDE_SURFACE=off|ELIDE_TERN_SURFACE=off|elide|--ignore-version|--no-env|--no-properties|/plugin/../dist/elide-tern-ios|list|--json")
check("explicit helper executable", table.concat(config.mobile({ ios = "/my custom/ios" }, "ios", "display"), "|"),
  "/my custom/ios|display")

-- The data folder's file when the plugin directory has none.
local user = { sdk = "/sdk" }
config = load({ ["/data/config.json"] = "user" }, { user = user })
check("data folder settings", config.load(), user)

-- The plugin directory's file first.
local local_settings = { sdk = "/checkout-sdk" }
config = load(
  { ["/plugin/config.json"] = "local", ["/data/config.json"] = "user" },
  { ["local"] = local_settings, user = user }
)
check("plugin directory settings win", config.load(), local_settings)

-- A file that is not a JSON object names itself, without falling back to the data folder's.
for what, decoded in pairs({ ["syntax error"] = {}, ["a string"] = { broken = "text" } }) do
  config = load({ ["/plugin/config.json"] = "broken", ["/data/config.json"] = "user" }, decoded)
  texts.user = user
  local got, invalid = config.load()
  check("invalid file (" .. what .. ") gives no settings", got, nil)
  check("invalid file (" .. what .. ") is named", invalid, "/plugin/config.json")
end

if failures > 0 then
  print("FAIL " .. failures .. " configuration case(s)")
  os.exit(1)
end
print("PASS configuration and helper lookup")
