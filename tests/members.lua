-- Unit tests for plugin/lib/members.luau: what `elide run` starts at a workspace root, read from
-- the manifests `elide project export` evaluates. Run: lua tests/members.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."
local members = dofile(here .. "/../plugin/lib/members.luau")

local failures = 0
local function check(what, got, want)
  if got ~= want then
    failures = failures + 1
    print(string.format("FAIL %s: got %q; want %q", what, tostring(got), tostring(want)))
  end
end
local function describe(choice)
  if choice == "root" then
    return "root"
  elseif choice.manifest then
    return choice.directory
  end
  local out = {}
  for _, member in ipairs(choice) do
    table.insert(out, member.directory .. "=" .. member.kind)
  end
  return table.concat(out, " ")
end
local function never()
  return false
end

-- The members of `../relay`, as `elide project export` evaluates them.
local relay = {
  { directory = "engine", manifest = { name = "engine", artifacts = { engine = { ["@type"] = "elide.jvm.Jar" } } } },
  {
    directory = "server",
    manifest = {
      name = "server",
      jvm = { main = "dev.elide.relay.server.MainKt" },
      artifacts = { relay = { ["@type"] = "elide.jvm.JvmApplication" } },
    },
  },
  { directory = "web", manifest = { name = "web", artifacts = { site = { ["@type"] = "elide.web.StaticSite" } } } },
  -- A library for both platforms: it declares `android` and `ios`, but builds no app.
  {
    directory = "ui",
    manifest = {
      name = "ui",
      android = {},
      ios = {},
      artifacts = { ui = { ["@type"] = "elide.android.AndroidAar" }, ["ui-ios"] = { ["@type"] = "elide.kotlin.Klib" } },
    },
  },
  {
    directory = "android",
    manifest = { name = "android", android = {}, artifacts = { app = { ["@type"] = "elide.android.AndroidApk" } } },
  },
  {
    directory = "ios",
    manifest = {
      name = "ios",
      ios = {},
      artifacts = { kit = { ["@type"] = "elide.kotlin.Framework" }, app = { ["@type"] = "elide.ios.IosApp" } },
    },
  },
}
local root = { name = "relay", jvm = nil, artifacts = { ["server-dist"] = { ["@type"] = "elide.artifacts.Archive" } } }
check("relay offers its runnable members, not the library", describe(members.default(root, relay, never)),
  "server=JVM android=Android ios=iOS")

-- One runnable member is Elide's own choice.
check("one runnable member", describe(members.default(root, { relay[1], relay[4], relay[6] }, never)), "ios")
-- Nothing runnable: the root runs, and says so itself.
check("nothing to run", describe(members.default(root, { relay[1], relay[4] }, never)), "root")
-- A root that runs itself is not asked about.
check("root with a main class", describe(members.default({ jvm = { main = "Main" } }, relay, never)), "root")
check("root declaring android", describe(members.default({ android = {} }, relay, never)), "root")
-- The root's entrypoint decides: a file at the root is the root's own, else the member it names.
check("entrypoint file", describe(members.default({ entrypoint = { "main.ts" } }, relay, function(entry)
  return entry == "main.ts"
end)), "root")
check("entrypoint member by directory", describe(members.default({ entrypoint = { "./ios/" } }, relay, never)), "ios")
check("entrypoint member by name", describe(members.default({ entrypoint = { "server" } }, relay, never)), "server")
-- A null JVM main (as the export writes an absent one) runs nothing.
check("null main", members.runnable({ jvm = { main = nil }, artifacts = {} }), nil)
check("a script entrypoint", members.runnable({ entrypoint = { "index.ts" } }), "Script")
-- `ios` without an app (a Kotlin framework for others) runs nothing.
check("ios library", members.runnable(relay[4].manifest), nil)

if failures > 0 then
  print("FAIL " .. failures .. " workspace member case(s)")
  os.exit(1)
end
print("PASS workspace members")
