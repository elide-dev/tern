-- Paused locals on hover in native editors: which locals a debug snapshot holds for the paused
-- frame, whether a hovered word names one, and its card. Pure and kept to the subset Luau shares
-- with Lua 5.4, so `tests/hover.lua` runs under plain `lua`.
local source = require("./source")

local M = {}

local MAX_VALUE = 1024

-- The snapshot's locals while they describe the current stop: stopped, at the same stop epoch, with
-- the same frame selected. Nil otherwise (running, a later stop, another frame, none read).
function M.current(snap)
  local debug = type(snap) == "table" and snap.debug
  local locals = type(debug) == "table" and debug.locals
  if type(locals) ~= "table" or debug.state ~= "stopped" then
    return nil
  end
  if locals.stop_epoch ~= debug.stop_epoch or locals.frame ~= debug.selected_frame then
    return nil
  end
  return locals
end

-- The first local named `word` whose scope covers one-based `line`. Locals come innermost scope
-- first, so a block's entry shadows the function's. An entry without a range (an adapter or
-- language that reports none) matches anywhere in the file.
function M.lookup(locals, word, line)
  for _, variable in ipairs(type(locals.variables) == "table" and locals.variables or {}) do
    if variable.name == word then
      local first, last = variable.start_line, variable.end_line
      if type(first) ~= "number" or (first <= line and (type(last) ~= "number" or line <= last)) then
        return variable
      end
    end
  end
  return nil
end

-- Zero-based line `index` of `text`, or nil past its end.
function M.line(text, index)
  local current = 0
  for line in string.gmatch(text .. "\n", "([^\n]*)\n") do
    if current == index then
      return line
    end
    current = current + 1
  end
  return nil
end

-- The byte index of the last byte before UTF-16 column `character` of `line` (0 at its start).
local function byte_before(line, character)
  local units, at = 0, 0
  for i = 1, #line do
    if units >= character then
      break
    end
    at = i
    units = units + source.units(string.sub(line, i, i))
    -- A 4-byte sequence counts two units on its lead byte; continuation bytes count none.
  end
  return at
end

-- Whether the word starting at UTF-16 column `character` follows a `.` (a property access, not a
-- local), spaces between allowed.
function M.member(line, character)
  if not line then
    return false
  end
  local at = byte_before(line, character)
  for i = at, 1, -1 do
    local byte = string.sub(line, i, i)
    if not string.find(byte, "%s") then
      return byte == "."
    end
  end
  return false
end

local LINE_COMMENT = { javascript = "//", typescript = "//", python = "#" }

-- Whether the word starting at UTF-16 column `character` of `line` is code: not inside a quoted
-- string opened on this line, nor after a line comment. Block comments and strings spanning lines
-- are not detected.
function M.code(line, character, language)
  if not line then
    return true
  end
  local stop = byte_before(line, character)
  local comment = LINE_COMMENT[language]
  local quote
  local i = 1
  while i <= stop do
    local byte = string.sub(line, i, i)
    if quote then
      if byte == "\\" then
        i = i + 1
      elseif byte == quote then
        quote = nil
      end
    elseif byte == "'" or byte == '"' or byte == "`" then
      quote = byte
    elseif comment and string.sub(line, i, i + #comment - 1) == comment then
      return false
    end
    i = i + 1
  end
  return quote == nil
end

-- The hover card: name and type, the value in a fence longer than any backtick run in it, and the
-- scope and line it was read at.
function M.card(variable, locals)
  local head = "**`" .. variable.name .. "`**"
  if type(variable.type_name) == "string" and variable.type_name ~= "" then
    head = head .. ": `" .. variable.type_name .. "`"
  end
  local value = tostring(variable.value or "")
  if #value > MAX_VALUE then
    local cut = MAX_VALUE
    while cut > 0 do
      local byte = string.byte(value, cut + 1)
      if not byte or byte < 0x80 or byte >= 0xC0 then
        break
      end
      cut = cut - 1
    end
    value = string.sub(value, 1, cut) .. "…"
  end
  local longest = 0
  for run in string.gmatch(value, "`+") do
    longest = math.max(longest, #run)
  end
  local fence = string.rep("`", math.max(3, longest + 1))
  return head
    .. "\n\n"
    .. fence
    .. "\n"
    .. value
    .. "\n"
    .. fence
    .. "\n\n_"
    .. tostring(variable.scope or "Locals")
    .. ", paused at line "
    .. tostring(locals.line)
    .. "_"
end

-- Whether the paused frame's file (`locals_path`, as the broker reported it: absolute under the
-- given or the canonical root, or relative) is the hovered file `ev_path` of project `root`.
function M.same_file(ev_path, locals_path, root, canonical)
  local relative = source.relative(ev_path, root)
  if not relative then
    return false
  end
  local roots = { root }
  if canonical then
    table.insert(roots, canonical)
  end
  return source.same(locals_path, ev_path, relative, roots)
end

-- The card for a hover, or nil. `hovered` is `{ path, word, line, character, language }` with a
-- zero-based line and UTF-16 character; `text` is the editor's text and `disk` the file's.
function M.resolve(snap, hovered, text, disk, root, canonical)
  local locals = M.current(snap)
  if not locals or not M.same_file(hovered.path, locals.path, root, canonical) then
    return nil
  end
  -- Values belong to the file on disk at the stop: an unsaved edit cannot be matched to them.
  if text == nil or #text > source.MAX_BYTES or text ~= disk then
    return nil
  end
  local line = M.line(text, hovered.line)
  if M.member(line, hovered.character) or not M.code(line, hovered.character, hovered.language) then
    return nil
  end
  local variable = M.lookup(locals, hovered.word, hovered.line + 1)
  return variable and M.card(variable, locals) or nil
end

return M
