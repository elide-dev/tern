-- Unit tests for plugin/lib/links.luau, the pure `elide://` parser. Run: lua tests/links.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."
local links = dofile(here .. "/../plugin/lib/links.luau")

local failures = 0
local function check(name, actual, expected)
  local function show(value)
    if type(value) ~= "table" then
      return tostring(value)
    end
    local keys = {}
    for key in pairs(value) do
      table.insert(keys, key)
    end
    table.sort(keys)
    local parts = {}
    for _, key in ipairs(keys) do
      table.insert(parts, key .. "=" .. tostring(value[key]))
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  if show(actual) ~= show(expected) then
    failures = failures + 1
    print("FAIL " .. name .. ": got " .. show(actual) .. ", want " .. show(expected))
  end
end

local p = links.parse
check("source", p("elide://source?path=/p/a.js&line=2&col=5"), { action = "source", path = "/p/a.js", line = 2, col = 5 })
check("source no line", p("elide://source?path=/p/a.js"), { action = "source", path = "/p/a.js" })
check(
  "source overlay",
  p("elide://source?path=/p/a.js&line=3&overlay=debug"),
  { action = "source", path = "/p/a.js", line = 3, overlay = "debug" }
)
check("source unknown overlay", p("elide://source?path=/p/a.js&overlay=hotness"), nil)
check("debug takes no overlay", p("elide://debug?root=/p&path=/p/a.js&overlay=debug"), { action = "debug", root = "/p", path = "/p/a.js" })
check("source root", p("elide://source?root=/p&path=/p/src/a.js&line=1"), {
  action = "source",
  root = "/p",
  path = "/p/src/a.js",
  line = 1,
})
check("scheme case", p("ELIDE://source?path=/p/a.js"), { action = "source", path = "/p/a.js" })
check("slash before query", p("elide://source/?path=/p/a.js"), { action = "source", path = "/p/a.js" })
check(
  "percent",
  p("elide://source?path=/p/Workspace%27s%20%CE%BB/a%2Bb.js"),
  { action = "source", path = "/p/Workspace's λ/a+b.js" }
)
check("plus literal", p("elide://source?path=/p/a+b.js"), { action = "source", path = "/p/a+b.js" })
check("unknown key ignored", p("elide://source?path=/p/a.js&v=2"), { action = "source", path = "/p/a.js" })
check("debug", p("elide://debug?root=/p&path=/p/main.js&line=3"), {
  action = "debug",
  root = "/p",
  path = "/p/main.js",
  line = 3,
})
check("tests", p("elide://tests?root=/p/"), { action = "tests", root = "/p" })

check("help", p("elide://help?topic=getting-started"), { action = "help", topic = "getting-started" })
check("help encoded", p("elide://help?topic=run%2Dtests"), { action = "help", topic = "run-tests" })
check("help digits", p("elide://help?topic=0x"), { action = "help", topic = "0x" })
check("help no topic", p("elide://help"), nil)
check("help empty topic", p("elide://help?topic="), nil)
check("help upper", p("elide://help?topic=Run"), nil)
check("help leading hyphen", p("elide://help?topic=-x"), nil)
check("help slash", p("elide://help?topic=a%2Fb"), nil)
check("help space", p("elide://help?topic=a%20b"), nil)
check("help quote", p("elide://help?topic=a%27b"), nil)
check("help dot", p("elide://help?topic=a.b"), nil)
check("help long", p("elide://help?topic=" .. string.rep("a", 129)), nil)
check("build", p("elide://build?root=/p&target=core%3Ajar"), { action = "build", root = "/p", target = "core:jar" })
check("build no target", p("elide://build?root=/p"), nil)
check("build empty target", p("elide://build?root=/p&target="), nil)
check("build option target", p("elide://build?root=/p&target=-x"), nil)
check("build encoded option target", p("elide://build?root=/p&target=%2Dx"), nil)
check("build space target", p("elide://build?root=/p&target=a%20b"), nil)
check("build long target", p("elide://build?root=/p&target=" .. string.rep("a", 257)), nil)
check("build no root", p("elide://build?target=jar"), nil)
check("toolchain", p("elide://toolchain?root=/p"), { action = "toolchain", root = "/p" })
check("toolchain tool", p("elide://toolchain?root=/p&tool=github%3Ao%2Fr"), { action = "toolchain", root = "/p", tool = "github:o/r" })
check("toolchain no root", p("elide://toolchain?tool=node"), nil)
check("toolchain option tool", p("elide://toolchain?root=/p&tool=-x"), nil)
check("toolchain space tool", p("elide://toolchain?root=/p&tool=a%20b"), nil)
check("toolchain long tool", p("elide://toolchain?root=/p&tool=" .. string.rep("a", 257)), nil)
check("tasks", p("elide://tasks?root=/p"), { action = "tasks", root = "/p" })
check("tasks no root", p("elide://tasks?x=1"), nil)
check("project", p("elide://project?root=/p"), { action = "project", root = "/p" })
check("project member", p("elide://project?root=/p&path=/p/libs/core"), { action = "project", root = "/p", path = "/p/libs/core" })
check("project member outside root", p("elide://project?root=/p&path=/q/app"), nil)
check("project member is root", p("elide://project?root=/p&path=/p"), nil)
check("project no root", p("elide://project?path=/p/app"), nil)
check("tests ignore target", p("elide://tests?root=/p&target=x"), { action = "tests", root = "/p" })
check("other scheme", p("https://example.com/?path=/p/a.js"), nil)
check("file scheme", p("file:///p/a.js"), nil)
check("unknown action", p("elide://trace?id=1"), nil)
check("no query", p("elide://tests"), nil)
check("fragment", p("elide://source?path=/p/a.js#x"), nil)
check("relative path", p("elide://source?path=a.js"), nil)
check("dotdot", p("elide://source?path=/p/../etc/passwd"), nil)
check("encoded dotdot", p("elide://source?path=/p/%2E%2E/etc/passwd"), nil)
check("dot", p("elide://source?path=/p/./a.js"), nil)
check("double slash", p("elide://source?path=/p//a.js"), nil)
check("root slash only", p("elide://tests?root=/"), nil)
check("outside root", p("elide://debug?root=/p&path=/q/main.js"), nil)
check("sibling prefix", p("elide://debug?root=/p&path=/pq/main.js"), nil)
check("root itself", p("elide://source?root=/p&path=/p"), nil)
check("debug without root", p("elide://debug?path=/p/main.js"), nil)
check("tests without root", p("elide://tests?path=/p"), nil)
check("bad escape", p("elide://source?path=/p/%zz.js"), nil)
check("truncated escape", p("elide://source?path=/p/a%4"), nil)
check("nul", p("elide://source?path=/p/a%00.js"), nil)
check("newline", p("elide://source?path=/p/a%0A.js"), nil)
check("duplicate", p("elide://source?path=/p/a.js&path=/etc/passwd"), nil)
check("no value", p("elide://source?path"), nil)
check("zero line", p("elide://source?path=/p/a.js&line=0"), nil)
check("negative line", p("elide://source?path=/p/a.js&line=-1"), nil)
check("text line", p("elide://source?path=/p/a.js&line=two"), nil)
check("huge line", p("elide://source?path=/p/a.js&line=99999999999"), nil)
check("col without line", p("elide://source?path=/p/a.js&col=2"), nil)
check("empty path", p("elide://source?path="), nil)
check("not a string", p(nil), nil)
check("too long", p("elide://source?path=/" .. string.rep("a", 9000)), nil)

check("known root", links.known("/p", { "/q", "/p" }), true)
check("unknown root", links.known("/x", { "/q", "/p" }), false)
check("prefix is not known", links.known("/p/sub", { "/p" }), false)
check("sibling prefix is not known", links.known("/px", { "/p" }), false)
check("no roots", links.known("/p", {}), false)
check("nil root", links.known(nil, { "/p" }), false)
check("within", links.within("/p/a", "/p"), true)
check("within prefix", links.within("/pa", "/p"), false)

if failures > 0 then
  print("FAIL " .. failures .. " link parser case(s)")
  os.exit(1)
end
print("PASS link parser")
