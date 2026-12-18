-- Unit tests for plugin/lib/hover.luau, paused locals on hover. Run: lua tests/hover.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."
-- The sibling resolver Tern provides to plugin modules.
function require(name)
  return dofile(here .. "/../plugin/lib/" .. string.match(name, "^%./(.+)$") .. ".luau")
end
local hover = require("./hover")

local failures = 0
local function check(name, got, want)
  if got ~= want then
    failures = failures + 1
    print(string.format("FAIL %s: got %q, want %q", name, tostring(got), tostring(want)))
  end
end
local function has(name, text, part)
  check(name, string.find(text, part, 1, true) ~= nil, true)
end

local function snapshot()
  return {
    debug = {
      state = "stopped",
      generation = "g",
      stop_epoch = 7,
      selected_frame = 1,
      locals = {
        stop_epoch = 7,
        frame = 1,
        path = "/p/a.mjs",
        line = 10,
        variables = {
          { name = "item", value = "3", type_name = "number", scope = "Block", start_line = 9, end_line = 12 },
          { name = "total", value = "42", type_name = "number", scope = "Local", start_line = 6, end_line = 14 },
          { name = "item", value = "outer", scope = "Local", start_line = 6, end_line = 14 },
        },
      },
    },
  }
end

local snap = snapshot()
check("current", hover.current(snap), snap.debug.locals)
snap = snapshot()
snap.debug.stop_epoch = 8
check("later stop", hover.current(snap), nil)
snap = snapshot()
snap.debug.selected_frame = 2
check("other frame", hover.current(snap), nil)
snap = snapshot()
snap.debug.state = "running"
check("running", hover.current(snap), nil)
snap = snapshot()
snap.debug.locals = nil
check("no locals", hover.current(snap), nil)
check("no snapshot", hover.current(nil), nil)
check("no debug", hover.current({ debug = false }), nil)

local locals = snapshot().debug.locals
check("lookup", hover.lookup(locals, "total", 11), locals.variables[2])
check("lookup prefix", hover.lookup(locals, "tot", 11), nil)
check("other function", hover.lookup(locals, "total", 3), nil)
check("after the function", hover.lookup(locals, "total", 15), nil)
check("block shadows inside", hover.lookup(locals, "item", 10), locals.variables[1])
check("function entry outside the block", hover.lookup(locals, "item", 13), locals.variables[3])
local rangeless = { variables = { { name = "total", value = "1" } } }
check("rangeless matches anywhere", hover.lookup(rangeless, "total", 300), rangeless.variables[1])

check("code", hover.code("  total += item;", 2, "javascript"), true)
check("line comment", hover.code("  // total", 5, "javascript"), false)
check("string", hover.code('  log("total")', 7, "javascript"), false)
check("template", hover.code("  `x ${total}`", 7, "javascript"), false)
check("escaped quote", hover.code([[  "a\"b" + total]], 11, "javascript"), true)
check("after division", hover.code("  total // x", 2, "javascript"), true)
check("python comment", hover.code("  # total", 4, "python"), false)
check("hash in javascript", hover.code("  # total", 4, "javascript"), true)
check("after closed string", hover.code("  'a' + total", 8, "javascript"), true)

check("line", hover.line("a\nb\nc", 1), "b")
check("first line", hover.line("a\nb", 0), "a")
check("past end", hover.line("a\nb", 5), nil)

check("member", hover.member("  obj.total", 6), true)
check("member spaced", hover.member("obj. total", 5), true)
check("plain", hover.member("  total", 2), false)
check("line start", hover.member("total", 0), false)
check("after call", hover.member("f(total)", 2), false)
-- UTF-16 columns: "é" is one unit and two bytes, "😀" two units and four bytes.
check("member after accent", hover.member("é.total", 2), true)
check("member after emoji", hover.member("😀.total", 3), true)
check("plain after emoji", hover.member("😀 total", 3), false)

local card = hover.card(locals.variables[2], locals)
has("card name", card, "`total`")
has("card type", card, "number")
has("card value", card, "\n42\n")
has("card scope", card, "_Local, paused at line 10_")
local fenced = hover.card({ name = "s", value = "a ``` b" }, locals)
has("longer fence", fenced, "````\na ``` b\n````")
check("no type", string.find(fenced, "**`s`**:", 1, true), nil)
local long = hover.card({ name = "s", value = string.rep("x", 5000) }, locals)
check("value clipped", #long < 1200, true)

check("same file canonical", hover.same_file("/tmp/p/a.mjs", "/private/tmp/p/a.mjs", "/tmp/p", "/private/tmp/p"), true)
check("same file relative", hover.same_file("/tmp/p/a.mjs", "a.mjs", "/tmp/p", "/private/tmp/p"), true)
check("other project same name", hover.same_file("/q/a.mjs", "/private/tmp/p/a.mjs", "/q", "/private/q"), false)
check("outside root", hover.same_file("/elsewhere/a.mjs", "/p/a.mjs", "/p", "/p"), false)
check("no path", hover.same_file("/p/a.mjs", nil, "/p", "/p"), false)

local text = table.concat({
  "function other() {",
  "  let total = 1;",
  "  return total;",
  "}",
  "",
  "function sum(items) {",
  "  let total = 0;",
  "  for (const item of items) {",
  "    debugger;",
  "    total += item;",
  "  }",
  "  const obj = { total };",
  "  return obj.total; // total",
  "}",
}, "\n")
local function hovered(line, character, word)
  return { path = "/p/a.mjs", word = word or "total", line = line, character = character, language = "javascript" }
end
local function resolve(snap, at, edited)
  return hover.resolve(snap, at, edited or text, text, "/p", "/p")
end
has("resolve in sum", resolve(snapshot(), hovered(9, 4)) or "", "\n42\n")
check("resolve in other", resolve(snapshot(), hovered(2, 9)), nil)
check("resolve member", resolve(snapshot(), hovered(12, 13)), nil)
check("resolve comment", resolve(snapshot(), hovered(12, 23)), nil)
check("resolve unsaved", resolve(snapshot(), hovered(9, 4), text .. " "), nil)
check("resolve no text", hover.resolve(snapshot(), hovered(9, 4), nil, text, "/p", "/p"), nil)
snap = snapshot()
snap.debug.state = "running"
check("resolve running", resolve(snap, hovered(9, 4)), nil)
check("resolve other file", hover.resolve(snapshot(), { path = "/p/b.mjs", word = "total", line = 9, character = 4 }, text, text, "/p", "/p"), nil)

if failures > 0 then
  print("FAIL " .. failures .. " hover case(s)")
  os.exit(1)
end
print("PASS hover")
