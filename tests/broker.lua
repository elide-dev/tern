-- Unit tests for plugin/lib/broker.luau's protocol check. Run: lua tests/broker.lua
local here = string.match(arg[0], "^(.*)/[^/]*$") or "."

local failures = 0
local function check(name, ok, detail)
  if not ok then
    failures = failures + 1
    print("FAIL " .. name .. (detail and (": " .. tostring(detail)) or ""))
  end
end

-- A fake `tern`: each process run answers from `answers` by its command word and is recorded;
-- a spawned child is kept in `spawned` with what was written to it, and timers run at once.
local ran
local answers
local spawned
_G.tern = {
  plugin = { dir = "/plugin", data = "/data" },
  fs = {
    exists = function()
      return true
    end,
    read = function()
      return "config"
    end,
  },
  json = {
    decode = function(text)
      if text == "config" then
        return { sdk = "/sdk", broker = "/bin/broker" }
      end
      return { ok = true, result = { answer = text } }
    end,
    encode = function()
      return "{}"
    end,
  },
  process = {
    run = function(argv, _, callback)
      table.insert(ran, argv[2])
      callback(answers[argv[2]])
    end,
    spawn = function(argv, options)
      table.insert(ran, table.concat(argv, " ", 2))
      spawned = { options = options, written = {}, killed = false }
      function spawned:write(data)
        table.insert(self.written, data)
      end
      function spawned:kill()
        self.killed = true
      end
      return spawned
    end,
  },
  timer = function(_, callback)
    callback()
  end,
}

-- The sibling resolver Tern provides to plugin modules.
function require(name)
  return dofile(here .. "/../plugin/lib/" .. string.match(name, "^%./(.+)$") .. ".luau")
end

local function load()
  ran, answers, spawned = {}, {}, nil
  return dofile(here .. "/../plugin/lib/broker.luau")
end

-- A broker that speaks the plugin's protocol is asked once, then only requests run.
local broker = load()
answers.protocol = { status = 0, stdout = "2\n" }
answers.request = { status = 0, stdout = "pong" }
local results = {}
broker.request({ op = "ping" }, function(result, err)
  table.insert(results, { result = result, err = err })
end)
broker.request({ op = "ping" }, function(result, err)
  table.insert(results, { result = result, err = err })
end)
check("asked once", table.concat(ran, ",") == "protocol,request,request", table.concat(ran, ","))
check("requests answered", results[1].result and results[2].result and not results[1].err, results[1].err)

-- A broker older than the check (no `protocol` command) is refused before any request.
broker = load()
answers.protocol = { status = 1, stdout = "", stderr = "Usage: …" }
local refused
broker.request({ op = "ping" }, function(_, err)
  refused = err
end)
check("old broker refused", refused and string.find(refused, "make broker", 1, true), refused)
check("no request to an old broker", table.concat(ran, ",") == "protocol", table.concat(ran, ","))

-- Another protocol is named in the refusal.
broker = load()
answers.protocol = { status = 0, stdout = "3" }
broker.request({ op = "ping" }, function(_, err)
  refused = err
end)
check("other protocol named", refused and string.find(refused, "speaks protocol 3", 1, true), refused)

-- A watch is one child: it is sent the request, each line it prints is an answer, and a
-- cancelled watch kills it and says nothing more.
broker = load()
answers.protocol = { status = 0, stdout = "2" }
local heard = {}
local watch = broker.watch({ op = "project_snapshot" }, 100, function(result, err, transport, ended)
  table.insert(heard, { result = result, err = err, transport = transport, ended = ended })
end)
check("watch spawned", table.concat(ran, ",") == "protocol,watch /data/projects 100", table.concat(ran, ","))
check("watch sent its request", spawned.written[1] == "{}\n", spawned.written[1])
spawned.options.stdout("first")
spawned.options.stdout("second")
check("watch answers", #heard == 2 and heard[2].result.answer == "second" and not heard[2].ended, #heard)
watch:cancel()
spawned.options.stdout("late")
spawned.options.exit({ status = -1, stderr = "" })
check("cancelled watch is silent", #heard == 2 and spawned.killed and watch.cancelled, #heard)

-- A watch whose child ends on its own says so once.
heard = {}
watch = broker.watch({ op = "project_snapshot" }, 100, function(result, err, transport, ended)
  table.insert(heard, { result = result, err = err, transport = transport, ended = ended })
end)
spawned.options.exit({ status = 1, stderr = "boom" })
spawned.options.stdout("late")
check(
  "ended watch reported once",
  #heard == 1 and heard[1].err == "boom" and heard[1].transport and heard[1].ended and watch.cancelled,
  #heard
)

if failures > 0 then
  os.exit(1)
end
print("broker.lua: all checks passed")
