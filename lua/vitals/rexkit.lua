-- RexKit for blocks written in Lua. Version 10.
-- https://github.com/ZBGC/rexkit/blob/main/docs/lua-kit.md (MIT license)
--
-- Copy this file beside your block. It adds what Rex's own functions don't have: programs that
-- keep running and feed the block, slow work, pictures, ready-made parts, settings, voice, questions to the user
-- on any device, and actions that blocks can find in each other.
--
-- It runs in three places: in the block's plugin, in the configuration file, which has to start
-- the background work, and with `rex do`, as that background work.
---@diagnostic disable

local kit = { version = 10 }
local MODULE, SHARED = ...
MODULE = MODULE or ""
local ACTION = "rexkit_live_" .. MODULE:gsub("%.rexkit$", ""):gsub("[^%w_]", "_")
local PROMPT = ACTION:gsub("^rexkit_live_", "rexkit_ask_")
local WINDOWS = package.config:sub(1, 1) == "\\"
local THIS_FILE = debug.getinfo(1, "S").source:gsub("^@", "")
-- The configuration's directory, which has the directories of all blocks.
local ROOT = type(SHARED) == "table" and SHARED.root
  or THIS_FILE:sub(1, -#(MODULE:gsub("%.", "/") .. ".lua") - 2)

-- `rexkit` keeps one kit that all blocks share. If it's later than this copy, the block gets that one, so
-- that one update is enough for every block. This copy is for when it's missing, older, or broken.
-- Every version from 5 on does it like this, so a later one still has to work when it's called this way:
-- with the name of the block's own copy, and a table with `root` and the `version` of that copy.
if type(SHARED) ~= "table" and MODULE:find("%.rexkit$") and MODULE ~= "rexkit.rexkit" then
  local path = ROOT .. "/rexkit/rexkit.lua"
  local file = io.open(path, "rb")
  local text = file and file:read("*a") or ""
  if file then file:close() end
  if (tonumber(text:match("local kit = { version = (%d+)")) or 0) > kit.version then
    local loaded, shared = pcall(loadstring(text, "@" .. path), MODULE, { root = ROOT, version = kit.version })
    if loaded and type(shared) == "table" then return shared end
  end
end

-- Seconds between two signs of life, and until a helper without them counts as gone.
local BEAT, GONE = 10, 35
-- The same for the runtime, which has only one process for all blocks.
local RUNTIME_BEAT, RUNTIME_GONE = 2, 7
-- Seconds until the runtime stops when no block needs it.
local IDLE = 20
-- The most text to hand over at once. A program that prints more loses the oldest.
local MOST = 200000

---------------------------------------------------------------------------------------------------
-- In the background: `rex do rexkit.lua --args JOB`

local function find_session(block_id)
  local sessions = rex.call("session.list", {})
  for _, session in ipairs(sessions and sessions.sessions or {}) do
    -- A script hears only from sessions that it has attached to. A block needs no attaching.
    if rex.args then rex.call("session.attach", { session_id = session.session_id }) end
    local listed = rex.call("session.list_blocks", { session_id = session.session_id })
    for _, block in ipairs(listed and listed.blocks or {}) do
      if block.block_id == block_id then return session.session_id, listed.blocks end
    end
  end
end

-- Where Rex's program is. The app starts its server without saying so, but what runs this is Rex too.
local found_rex
local function rex_program()
  if found_rex then return found_rex end
  local set, dir = os.getenv("REX_BIN"), os.getenv("REX_BIN_DIR")
  if set then return set end
  if dir then return dir .. package.config:sub(1, 1) .. (WINDOWS and "rex.exe" or "rex") end
  if WINDOWS then return "rex.exe" end
  local ask = "readlink /proc/$PPID/exe 2>/dev/null || ps -o comm= -p $PPID"
  local parent = rex.exec({ "/bin/sh", "-c", ask }, { timeout = 5 })
  found_rex = parent and parent.stdout:match("^(/[^\n]*/rex)\n") or "rex"
  return found_rex
end

-- Stops a program, and what it started. `kill` alone leaves the children of a detached one.
local function stop_program(program, detached)
  if detached and WINDOWS then
    rex.exec.start({ "taskkill", "/T", "/F", "/PID", tostring(program.pid) }, { detach = true })
  elseif detached then
    local group = "kill -TERM -" .. program.pid .. " 2>/dev/null"
    rex.exec.start({ "/bin/sh", "-c", group }, { detach = true })
  else
    program:kill()
  end
end

-- Runs one source for one block, and calls `done` once it isn't needed any more. Nothing here waits
-- for a program, because that would hold up every other job.
local function run(job, id, shared, watch, done)
  local source, session = job.source, nil
  local timers, program, over = {}, nil, false
  local file, path -- what `kit.work` got so far
  local options = { cwd = source.cwd, env = {}, stdin = source.stdin or nil }
  -- Rex stops what a callback started when the callback ends, unless it's detached.
  options.detach = shared or source.every ~= nil
  for key, value in pairs(source.env or {}) do options.env[key] = value end
  if not options.env.PATH and rex.exec.login_path then
    options.env.PATH = rex.exec.login_path()
  end

  local function every(seconds, task) timers[#timers + 1] = rex.every(seconds, task) end
  local function finish()
    if over then return end
    over = true
    for _, timer in ipairs(timers) do timer:cancel() end
    if program and program:running() then
      stop_program(program, options.detach)
      watch("del", program.pid)
    end
    if file then file:close() end
    if path then os.remove(path) end
    done()
  end

  local function call(data)
    return session and rex.call("block.method", {
      session_id = session,
      block_id = job.block,
      method = "rexkit_live",
      args = { token = job.token, data = rex.json.encode(data), helper = id },
    })
  end
  -- Stops when the block is closed, or has another helper in place of this one.
  local function give(data)
    if over then return end
    local reply = call(data)
    if not reply then
      session = find_session(job.block) -- its window may have moved to another session
      reply = call(data)
    end
    if not reply or (reply.result or reply).stop then finish() end
  end

  -- Starts the program once. `ended` gets its exit code, and what it wrote to stderr.
  local function launch(on_text, ended)
    local pending, errors, began = "", "", rex.time.monotonic()
    options.stdout = function(text)
      if file then file:write(text) end
      if on_text or not file then pending = (pending .. text):sub(-MOST) end
    end
    options.stderr = function(text) errors = (errors .. text):sub(-2000) end
    local err
    local command = source.command
    if source.host then
      local args = rex.json.encode({ rexkit_host = source })
      command = { rex_program(), "do", "--autostart=false", THIS_FILE, "--args", args }
    end
    program, err = rex.exec.start(command, options)
    if not program then return ended(-1, tostring(err), "") end
    local mine, timer, late = program, nil, false
    watch("add", mine.pid)
    -- Several lines at once, because each call makes the block draw.
    timer = rex.every(source.pace or 0.1, function()
      local running = mine:running()
      if on_text then
        local whole, rest = pending:match("^(.*\n)(.*)$")
        if not running then whole, rest = pending, "" end
        if whole and whole ~= "" then
          pending = rest
          on_text(whole)
        end
      end
      if not running then
        timer:cancel()
        watch("del", mine.pid)
        local result = mine:wait(2)
        ended(result and result.code or -1, errors, pending, late)
      elseif not source.host and rex.time.monotonic() - began > (source.timeout or source.every and 60 or math.huge) then
        late = true
        stop_program(mine, options.detach)
      end
    end)
    timers[#timers + 1] = timer
  end

  give({}) -- claims the job
  if over then return finish end
  every(shared and RUNTIME_BEAT or BEAT, function() give({}) end)
  if source.host then
    local last
    launch(function(text)
      -- A line for each run. Only the latest counts.
      local line = text:match("([^\n]+)\n*$")
      local fine, data = pcall(rex.json.decode, line or "")
      if fine and type(data) == "table" and line ~= last then
        last = line
        give(data)
      end
    end, function(code, errors)
      give({ ended = code, error = errors:match("[^\n]+") or source.host .. " doesn't answer" })
      finish()
    end)
  elseif source.command and source.every then
    local last
    local function look()
      if program and program:running() then return end
      launch(nil, function(code, errors, text)
        if last == code .. text then return end
        last = code .. text
        give({ text = text, code = code, error = code ~= 0 and errors or nil })
      end)
    end
    look()
    every(source.every, look)
  elseif source.work then
    -- Through a file, because a block takes at most 1 MiB at once, and only text.
    path = os.tmpname()
    local err
    file, err = io.open(path, "wb")
    if not file then
      give({ ended = -1, error = tostring(err) })
      finish()
      return finish
    end
    launch(source.progress and function(text) give({ text = text }) end, function(code, errors, _, late)
      file:close()
      file = nil
      if late then code, errors = -1, "it took longer than " .. source.timeout .. " seconds" end
      if code ~= 0 and errors == "" then errors = "it ended with code " .. code end
      give({ ended = code, error = code ~= 0 and errors or nil, path = path })
      finish()
    end)
  elseif source.command then
    launch(function(text) give({ text = text }) end, function(code, errors)
      give({ ended = code, error = errors ~= "" and errors or nil })
      finish()
    end)
  end
  return finish, give, function(text) if program then program:write(text) end end
end

-- Rex doesn't stop detached programs, so this does once its input ends: when the runtime stops, also
-- if it crashed or Rex is gone. It gets a line for each program that starts or ends.
local WATCHDOG = [[
trap '' HUP INT TERM
all=
while read -r what pid; do
  rest=
  for one in $all; do [ "$one" = "$pid" ] || rest="$rest $one"; done
  all=$rest
  [ "$what" = add ] && all="$all $pid"
done
for one in $all; do kill -TERM "-$one" 2>/dev/null || kill -TERM "$one" 2>/dev/null; done
]]

local WATCHDOG_WINDOWS = [[
$all = @{}
while ($null -ne ($line = [Console]::In.ReadLine())) {
  $what, $id = $line.Trim() -split ' '
  if ($what -eq 'add') { $all[$id] = 1 } else { $all.Remove($id) }
}
foreach ($id in $all.Keys) { taskkill /T /F /PID $id 2>$null | Out-Null }
]]

-- What a script hears has to be said while it loads, so the shared helper listens to all of these.
local EVENTS = {
  "window_created", "window_closed", "window_label_changed", "active_window_changed",
  "block_created", "block_closed", "block_owner_changed", "session_label_changed",
  "session_view_changed", "client_connected", "client_disconnected", "client_connection_changed",
  "creator_changed", "terminal.child_exited", "terminal.pwd_changed", "terminal.title_changed",
  "terminal.bell", "terminal.process_changed", "terminal.ports_changed", "terminal.size_changed",
  "terminal.selection_copied", "terminal.url_clicked", "terminal.desktop_notification",
  "terminal.progress_report", "terminal.clipboard_written", "terminal.program_status_changed",
  "terminal.program_status_removed", "terminal.program_resume_changed", "session_created",
  "session_destroyed", "client_joined", "client_left", "client_changed", "keymap_changed",
  "hosts_changed", "tailscale_status_changed",
}

-- A helper for one block's source.
local function work_alone(job)
  -- A block that is just being made isn't in the list yet.
  for _ = 1, 50 do
    if find_session(job.block) then break end
    rex.sleep(0.1)
  end
  local id = "own-" .. job.token
  local stop, give, write
  for _, event in ipairs(job.source.events or {}) do
    rex.on(event, function(ctx, ev)
      if give then
        give({ event = event, fields = ev, block_id = ctx.block_id, session_id = ctx.session_id })
      end
    end)
  end
  rex.on("block_event", function(ctx, ev)
    local fields = ev.payload or ev.data or ev
    if ctx.block_id ~= job.block or fields.token ~= job.token then return end
    if ev.name == "rexkit_write" and write then write(fields.text) end
    if ev.name == "rexkit_stop" and stop then stop() end
  end)
  stop, give, write = run(job, id, false, function() end, function() rex.stop(0) end)
end

-- Follows every coding agent, and any other program that reports its status to Rex. It looks at
-- everything once, and then only at what changed.
local URGENCY = { blocked = 5, error = 4, working = 3, done = 2, idle = 1 }
local function follow_agents()
  local agents = {}
  local self = { agents = agents, changed = true }

  function self.forget(block_id)
    if agents[block_id] then agents[block_id], self.changed = nil, true end
  end

  function self.look(session_id, block_id, label)
    local function ask(method, args)
      local reply = rex.call("block.method", {
        session_id = session_id, block_id = block_id, method = method, args = args or {},
      })
      return reply and (reply.result or reply) or {}
    end
    -- A program can report several, such as one for each subagent. The most urgent one counts.
    local top, root
    for _, record in ipairs(ask("program_status").records or {}) do
      if not record.id then root = record end
      if not top or (URGENCY[record.state] or 0) > (URGENCY[top.state] or 0) then top = record end
    end
    if not top then return self.forget(block_id) end
    root = root or top
    local old = agents[block_id]
    local process = ask("process").foreground or {}
    agents[block_id] = {
      block_id = block_id,
      session_id = session_id,
      label = label or (old and old.label),
      app = root.effective_app or root.app or top.effective_app or top.app,
      state = top.state,
      kind = top.kind,
      message = top.msg or root.msg,
      directory = process.cwd,
      title = ask("title").title,
      since = old and old.state == top.state and old.since or rex.time.now(),
    }
    self.changed = true
  end

  function self.look_everywhere(sessions)
    local open = {}
    for _, session in ipairs(sessions) do
      local listed = rex.call("session.list_blocks", { session_id = session.session_id })
      for _, block in ipairs(listed and listed.blocks or {}) do
        if block.creator_name == "com.superlogical.terminal" then
          open[block.block_id] = true
          self.look(session.session_id, block.block_id, block.label)
        end
      end
    end
    for block_id in pairs(agents) do
      if not open[block_id] then self.forget(block_id) end
    end
  end

  -- Those that need you come first, and then the latest.
  function self.list()
    local list = {}
    for _, agent in pairs(agents) do list[#list + 1] = agent end
    table.sort(list, function(a, b)
      local x, y = URGENCY[a.state] or 0, URGENCY[b.state] or 0
      if x ~= y then return x > y end
      if a.since ~= b.since then return a.since > b.since end
      return a.block_id < b.block_id
    end)
    return list
  end
  return self
end

-- The runtime: one helper for the sources of every block, also of different plugins.
local function serve()
  local id = "runtime-" .. rex.time.now()
  local watchdog
  local function watch(what, pid)
    if not (watchdog and watchdog:running()) then
      local command = WINDOWS and { "powershell", "-NoProfile", "-Command", WATCHDOG_WINDOWS }
        or { "/bin/sh", "-c", WATCHDOG }
      watchdog = rex.exec.start(command, { detach = true, stdin = true })
    end
    if watchdog then watchdog:write(what .. " " .. pid .. "\n") end
  end
  local jobs, attached, idle, known = {}, {}, rex.time.monotonic(), {}
  local agents, looked, sessions = nil, 0, {}
  local function wants_agents()
    for _, job in pairs(jobs) do if job.agents then return true end end
  end
  -- Tells the blocks that want to know, or only `one`.
  local function tell_agents(one)
    local list = agents.list()
    for _, job in pairs(jobs) do
      if job.agents and job.give and (not one or job == one) then job.give({ agents = list }) end
    end
  end
  local function attach()
    local listed = rex.call("session.list", {})
    if not listed then -- Rex is gone
      for _, job in pairs(jobs) do if job.stop then job.stop() end end
      rex.stop(0)
    end
    sessions = listed.sessions or {}
    for _, session in ipairs(sessions) do
      if not attached[session.session_id] then
        attached[session.session_id] = true
        rex.call("session.attach", { session_id = session.session_id })
      end
    end
  end
  for _, event in ipairs(EVENTS) do
    known[event] = pcall(rex.on, event, function(ctx, ev)
      if agents and event == "block_closed" then agents.forget(ev.block_id)
      elseif agents and event:find("^terminal%.program_status") then
        agents.look(ctx.session_id, ctx.block_id)
      end
      for _, job in pairs(jobs) do
        if job.give and job.events[event] then
          job.give({ event = event, fields = ev, block_id = ctx.block_id, session_id = ctx.session_id })
        end
        if event == "block_closed" and job.block == ev.block_id and job.stop then job.stop() end
      end
    end)
  end
  rex.on("block_event", function(ctx, ev)
    local fields = ev.payload or ev.data or ev
    if ev.name == "rexkit_write" then
      local job = jobs[fields.token]
      if job and job.block == ctx.block_id and job.write then job.write(fields.text) end
    elseif ev.name == "rexkit_stop" then
      local job = jobs[fields.token]
      if job and job.block == ctx.block_id and job.stop then job.stop() end
    elseif ev.name == "rexkit_want" and not jobs[fields.token] then
      local wanted = rex.json.decode(fields.job)
      if not wanted or wanted.block ~= ctx.block_id then return end
      local job = { block = wanted.block, events = {}, agents = wanted.source.agents }
      for _, event in ipairs(wanted.source.events or {}) do
        if not known[event] then return end -- the block then starts a helper of its own
        job.events[event] = true
      end
      jobs[fields.token] = job
      job.stop, job.give, job.write = run(wanted, id, true, watch, function()
        jobs[fields.token] = nil
        idle = rex.time.monotonic()
      end)
      if job.agents and jobs[fields.token] then
        if not agents then
          agents, looked = follow_agents(), rex.time.monotonic()
          attach()
          agents.look_everywhere(sessions)
        end
        tell_agents(job)
      end
    end
  end)
  -- Several changes at once, such as from an agent and its subagents.
  rex.every(0.15, function()
    if not (agents and agents.changed) then return end
    agents.changed = false
    tell_agents()
  end)
  rex.after(0, attach)
  rex.every(1, function()
    attach()
    -- For what an event didn't say, such as another folder or title.
    if agents and not wants_agents() then agents = nil
    elseif agents and rex.time.monotonic() - looked > 15 then
      looked = rex.time.monotonic()
      agents.look_everywhere(sessions)
    end
    if not next(jobs) and rex.time.monotonic() - idle > IDLE then rex.stop(0) end
  end)
end

-- On this computer: finds the other one, and an open session there, in which its programs can run. The same
-- file then runs there, and what it prints is passed on.
local function follow_host(source)
  local function fail(problem)
    io.stderr:write(source.host, ": ", (tostring(problem):gsub("^%s*Error: ", "")), "\n")
    rex.stop(1)
  end
  local endpoints
  for _, one in ipairs((rex.call("hosts.list", {}) or {}).hosts or {}) do
    if one.label:lower() == source.host:lower() then endpoints = one.endpoints end
  end
  if not endpoints then return fail("no host has this name. See: rex hosts") end
  local server, session, problem
  for _, endpoint in ipairs(endpoints) do
    server = { rex_program(), "--autostart=false", "-S", endpoint, "do" }
    local ask = { unpack(server) }
    for _, word in ipairs{ "-e", 'return rex.call("session.list", {})', "--json" } do ask[#ask + 1] = word end
    local reply, err = rex.exec(ask, { timeout = 15 })
    local fine, listed = pcall(rex.json.decode, reply and reply.stdout or "")
    if reply and reply.code == 0 and fine and type(listed) == "table" then
      problem = "open a session there first. Its programs run in one"
      for _, one in ipairs(listed.sessions or {}) do
        -- Rather not one that Rex made for a block of another host, because that ends with the block.
        if not session or not (one.label or ""):find("%(remote%)$") then session = one.session_id end
      end
      break
    end
    problem = reply and reply.stderr:match("[^\n]+") or err or "no answer"
  end
  if not session then return fail(problem or "it has no address") end
  for _, word in ipairs{ "-s", session, THIS_FILE, "--args", rex.json.encode({ rexkit_there = source }) } do
    server[#server + 1] = word
  end
  local errors = ""
  local there, err = rex.exec.start(server, {
    stdout = function(text) io.stdout:write(text) io.stdout:flush() end,
    stderr = function(text) errors = (errors .. text):sub(-2000) end,
  })
  if not there then return fail(err) end
  rex.every(0.5, function()
    if not there:running() then fail(errors:match("Error: [^\n]+") or "the connection ended") end
  end)
end

-- For the other computer.
local function work_there(source)
  local job = source.there
  local function look()
    local result, err = rex.exec.session(job.command, {
      cwd = job.cwd, env = job.env, timeout = source.timeout or 30, max_bytes = 60000,
    })
    local data = { error = tostring(err), code = -1 }
    if result then
      local late = result.timed_out and "it took too long"
      data = { text = result.output, code = result.code, error = late or result.code ~= 0 and result.output or nil }
    end
    io.stdout:write(rex.json.encode(data), "\n")
    io.stdout:flush()
  end
  look()
  rex.every(source.every, look)
end

if rex.args and rex.args.rexkit_host then
  follow_host(rex.args.rexkit_host)
  return
elseif rex.args and rex.args.rexkit_there then
  work_there(rex.args.rexkit_there)
  return
elseif rex.args and rex.args.rexkit_job then
  work_alone(rex.args.rexkit_job)
  return
elseif rex.args and rex.args.rexkit_runtime then
  serve()
  return
end

---------------------------------------------------------------------------------------------------
-- In the configuration file

local RUNTIME = "rexkit_runtime"

local function start_helper(args)
  local started, err = rex.exec.start(
    { rex_program(), "do", "--all", "--autostart=false", THIS_FILE, "--args", rex.json.encode(args) },
    { detach = true }
  )
  if not started then error(err .. ". Set REX_BIN to the path of Rex's program", 0) end
  return started
end

-- The blocks that can open a type of file, with the best one first: a list of { flavor, title }. Not for
-- `draw`.
function kit.openers(mime)
  local found = {}
  local listed = rex.call("block_creator.list", {})
  for _, creator in ipairs(listed and listed.creators or {}) do
    for _, flavor in ipairs(creator.flavors or {}) do
      local best
      for _, claim in ipairs(flavor.open or {}) do
        for _, claimed in ipairs(claim.types or {}) do
          local exact = claimed == mime and 4 or claimed == mime:match("^[^/]+") .. "/*" and 2
            or claimed == "*/*" and 0
          if exact then best = math.max(best or 0, exact + (claim.rank == "fallback" and 0 or 1)) end
        end
      end
      if best then
        found[#found + 1] = { flavor = flavor.flavor, title = flavor.title or flavor.flavor, best = best }
      end
    end
  end
  table.sort(found, function(a, b)
    if a.best ~= b.best then return a.best > b.best end
    return a.flavor < b.flavor
  end)
  for _, one in ipairs(found) do one.best = nil end
  return found
end

-- Call this once from your plugin's init.lua, after `rex.plugin`: only the configuration can
-- start a program that keeps running.
function kit.setup()
  rex.action{
    name = ACTION,
    title = "RexKit: Work in the Background for " .. MODULE:gsub("%.rexkit$", ""),
    description = "A block does this itself when it needs live data.",
    args = { job = "string" },
    run = function(_, args) start_helper({ rexkit_job = rex.json.decode(args.job) }) end,
  }
  -- Only an action can ask, and `kit.prompt` waits for it outside the block.
  rex.action{
    name = PROMPT,
    title = "RexKit: Ask a Question for " .. MODULE:gsub("%.rexkit$", ""),
    description = "A block does this itself when it has a question.",
    args = { question = "string" },
    run = function(_, args)
      local question = rex.json.decode(args.question)
      local answer, why, detail = (question.items and rex.ui.pick or rex.ui.input)(question)
      return { answer = answer, why = why, detail = detail }
    end,
  }
end

-- Rex can open files in a block, drag them, and show pictures in it, but its Lua functions can't ask for
-- that yet. This runs the plugin as Rex does, and adds it to what the plugin sends: to the first line,
-- which says what it offers, and to the screen. Anything it doesn't expect goes through as it is.
local LAUNCHER = [=[
use strict;
use IO::Select;
use IO::Socket::UNIX;
use MIME::Base64;
use POSIX ();
my ($rex, $root, $file, $images) = @ARGV;
my @run = ($rex, "__internal", "lua-plugin", "--root=$root", "--file=$file", "--endpoint=$ENV{REX_SERVER}");
my ($in, $out) = ($ENV{REX_PLUGIN_PIPES} || "") =~ /^(\d+),(\d+)$/;
exec @run unless defined $out;
$SIG{PIPE} = $SIG{CHLD} = "IGNORE";

sub put {
  my ($to, $data) = @_;
  while (length $data) {
    my $n = POSIX::write($to, $data, length $data) or return;
    substr($data, 0, $n) = "";
  }
  return 1;
}
sub get { my $data; return POSIX::read($_[0], $data, 65536) ? $data : "" }
sub line {
  my ($from, $data) = ($_[0], "");
  while ($data !~ /\n/) { my $more = get($from); return $data if $more eq ""; $data .= $more }
  return $data;
}

# The screen goes through a socket of our own.
my ($hello, $dir, $listen, $real) = ("", undef, undef, undef);
if ($images) {
  $hello = line($in);
  if ($hello =~ /"data_endpoint":"(\/[^"\\]+)"/) {
    $real = $1;
    # Rex may stop this before it can clean up.
    for my $left (glob "/tmp/rexkit-[0-9]*-[0-9]*") {
      next if !-o $left || -l $left || $left !~ /-(\d+)-\d+$/ || kill 0, $1;
      unlink glob "$left/*";
      rmdir $left;
    }
    $dir = "/tmp/rexkit-" . $$ . "-" . time;
    if (mkdir $dir, 0700) {
      $listen = IO::Socket::UNIX->new(Local => "$dir/s", Listen => 64);
      if ($listen) {
        $hello =~ s/"data_endpoint":"[^"]+"/"data_endpoint":"$dir\/s"/;
        $ENV{REXKIT_IMAGES} = $dir;
      }
    }
  }
}
my ($up_out, $up_in) = POSIX::pipe();
my ($down_out, $down_in) = $images ? POSIX::pipe() : ();
my $pid = fork;
if (!defined $pid or $pid) {
  # In this same process, by which Rex knows the plugin.
  POSIX::dup2($up_in, $out);
  POSIX::dup2($down_out, $in) if $images;
  POSIX::close($_) for grep { defined } $up_out, $up_in, $down_out, $down_in;
  exec @run;
}
POSIX::close($_) for grep { defined } $up_in, $down_out;
POSIX::close($in) unless $images;

sub offer {
  my $line = $_[0];
  my $list = sub {
    my ($found) = $line =~ /Rex $_[0] \(RexKit\): ([-a-z0-9+.\/*, ]+);/;
    return $found ? join(",", map { "\"$_\"" } split /, /, $found) : "";
  };
  my ($opens, $drops, $drags) = ($list->("opens"), $list->("drops"), $list->("drags"));
  my $more = ($opens ? "\"open\":[{\"types\":[$opens],\"many\":true}]," : "")
    . ($drops ? "\"drop\":[$drops]," : "") . ($drags ? "\"drag\":true," : "");
  my $flavors = () = $line =~ /"flavors":\[\{/g;
  $line =~ s/"flavors":\[\{/"flavors":[{$more/ if $flavors == 1 && $line !~ /"(?:open|drop)":\[|"drag":true/;
  return $line;
}

# Pictures use the kitty graphics protocol. The block prints a placeholder for each cell, in a color that
# is the picture's number, and Rex's Lua lets everything but the placeholder itself through.
sub screen {
  my ($plugin, $server) = @_;
  my ($held, $begun, $behind, %sent, %group) = ("", 0, 0);
  my $both = IO::Select->new($plugin, $server);
  my $transmit = sub {
    my ($keys, $picture) = @_;
    my ($data, $all) = (encode_base64(do { local $/; <$picture> }, ""), "");
    while (length $data) {
      my $part = substr($data, 0, 4096, "");
      $all .= "\e_G${keys}m=" . (length $data ? 1 : 0) . ";$part\e\\";
      $keys = "";
    }
    return $all;
  };
  my $send = sub {
    my ($text, $pictures, $after) = ($_[0], "", "");
    while ($text =~ /38;2;(\d+);(\d+);(\d+)[0-9;]*m\xef\xbf\xbd(?=[\xcc\xcd\xd2-\xdf\xe0\xe1])/g) {
      my $id = $1 * 65536 + $2 * 256 + $3;
      open(my $wanted, "<", "$dir/$id") or next;
      my ($columns, $rows, $old, $group, $back, $path) = split / /, <$wanted>, 6;
      # What is behind the whole block, below its text. It's sent once.
      if ($back != $behind) {
        $after .= "\e_Ga=d,d=I,i=$behind,q=2\e\\" if $behind;
        $behind = 0;
        if ($back && open(my $its, "<", "$dir/$back")) {
          my ($wide, $tall, $file) = split / /, <$its>, 3;
          if (open(my $picture, "<:raw", $file)) {
            $behind = $back;
            $pictures .= "\e7\e[H" . $transmit->("a=T,i=$back,c=$wide,r=$tall,z=-1073741825,C=1,f=100,q=2,", $picture) . "\e8";
          }
        }
      }
      my $size = "c=$columns,r=$rows";
      next if ($sent{$id} || "") eq $size;
      if ($sent{$id}) {
        $pictures .= "\e_Ga=d,d=i,i=$id,q=2\e\\\e_Ga=p,U=1,i=$id,$size,q=2\e\\";
        $sent{$id} = $size;
        next;
      }
      open(my $picture, "<:raw", $path) or next;
      $sent{$id} = $size;
      # Of a group, such as the frames of a video, Rex keeps only the one on the screen. The last one goes
      # once this one is there, so that nothing flickers.
      if ($group ne "-") {
        my $last = $group{$group} || $id;
        $after .= "\e_Ga=d,d=I,i=$last,q=2\e\\" if $last != $id;
        delete $sent{$last} if $last != $id;
        $group{$group} = $id;
      }
      $pictures .= "\e_Ga=d,d=I,i=$old,q=2\e\\" if $old;
      $pictures .= $transmit->("a=T,U=1,i=$id,$size,f=100,q=2,", $picture);
    }
    $text =~ s/\xef\xbf\xbd(?=[\xcc\xcd\xd2-\xdf\xe0\xe1])/\xf4\x8e\xbb\xae/g;
    return put(fileno $server, $pictures . $text . $after);
  };
  while ($both->count) {
    for my $ready ($both->can_read) {
      my $data = get(fileno $ready);
      if ($ready == $server) {
        next if $data ne "" && put(fileno $plugin, $data);
        $both->remove($server);
        shutdown($plugin, 1);
      } elsif ($data eq "") {
        put(fileno $server, $held);
        $both->remove($plugin);
        shutdown($server, 1);
      } else {
        $held .= $data;
        # The first bytes say which block this is. After them, each drawing ends in the same way.
        if (!$begun) {
          next if length $held < 17;
          put(fileno $server, substr($held, 0, 17, ""));
          $begun = 1;
        }
        my $end = rindex($held, "\e[?2026l");
        $send->(substr($held, 0, $end + 8, "")) if $end >= 0;
        if ($held !~ /\e\[\?2026h|\e[\[?0-9;]*$/ || length $held > 8e6) {
          $send->($held);
          $held = "";
        }
      }
    }
  }
}

put($down_in, $hello) if $images;
my $first = 1;
my %pipes = ($up_out => $out, $images ? ($in => $down_in) : ());
my %handles;
for my $fd (keys %pipes) { open($handles{$fd}, "<&=", $fd) }
my $all = IO::Select->new(values %handles, $listen ? $listen : ());
while (1) {
  for my $ready ($all->can_read) {
    if ($listen && $ready == $listen) {
      my $plugin = $listen->accept or next;
      if (!fork) {
        POSIX::close($_) for %pipes;
        my $server = IO::Socket::UNIX->new(Peer => $real);
        screen($plugin, $server) if $server;
        POSIX::_exit(0);
      }
      next;
    }
    my $from = fileno $ready;
    my $data = $first && $from == $up_out ? line($from) : get($from);
    if ($first && $from == $up_out) { $first = 0; $data = offer($data) }
    if ($data eq "" || !put($pipes{$from}, $data)) {
      if ($dir) { unlink glob "$dir/*"; rmdir $dir }
      POSIX::_exit(0);
    }
  }
}
]=]

-- Windows has no Perl for the launcher, so `rexkit` does its work. Returns one that can, and Rex's path.
local function picture_proxy()
  local places, paths = { os.getenv("REXKIT_BIN") }, os.getenv("PATH") or ""
  local installed = os.getenv("LOCALAPPDATA")
  if installed then paths = installed .. "\\Programs\\rexkit;" .. paths end
  for dir in paths:gmatch("[^;]+") do places[#places + 1] = dir:gsub('"', "") .. "\\rexkit.exe" end
  for _, place in ipairs(places) do
    local file = io.open(place, "rb")
    if file then
      file:close()
      -- One that is too old fails.
      local ran, found = pcall(rex.exec, { place, "__internal", "picture-proxy", "--check", "--rex", rex_program() },
        { timeout = 5 })
      local program = ran and found and found.code == 0 and found.stdout:match("^picture%-proxy 1\r?\n([^\r\n]+)")
      if program then return place, program end
    end
  end
end

-- Whether the block in `text` has something that is drawn as a picture.
local function shows_pictures(text)
  for _, one in ipairs{ "kit%.image%(", "kit%.play%(", "kit%.canvas%(", "kit%.show%(", "\n%s*ui%s*=[^=]", "\n%s*settings%s*=[^=]" } do
    if text:find(one) then return true end
  end
end

-- Like `rex.plugin`, for a block with `opens`, `drops`, `drags`, `kit.image`, `kit.play`, `kit.canvas`, `ui` or `settings`.
-- Where that isn't possible, such as in a version of Rex that works differently, the block loads as always, without them.
-- On Windows only `kit.image` works, and only with `rexkit` installed. Returns whether all that the block has is possible.
function kit.plugin(options)
  local root = ROOT
  local file = root .. "/" .. (options.module or ""):gsub("%.", "/") .. ".lua"
  local source, can, program, proxy = io.open(file, "rb"), false, nil, nil
  if source and WINDOWS then
    local text = source:read("*a") or ""
    if text:find("kit%.image%(") then proxy, program = picture_proxy() end
    -- Not for files and dragging, which the proxy doesn't add.
    can = proxy and not (text:find("opens%s*=") or text:find("drops%s*=") or text:find("drags%s*="))
  elseif source then
    -- The whole path, because a plugin has another PATH.
    local look = 'command -v "$1" && perl -MIO::Select -MIO::Socket::UNIX -MMIME::Base64 -MPOSIX -e 1 '
      .. '&& "$1" __internal lua-plugin --help'
    local found = rex.exec({ "/bin/sh", "-c", look, "rexkit", rex_program() }, { timeout = 5 })
    local help = found and found.code == 0 and found.stdout or ""
    program = help:match("^(/[^\n]+)")
    can = program and help:find("--root ", 1, true) and help:find("--file ", 1, true)
      and help:find("--endpoint ", 1, true)
  end
  if source and (can or proxy) then
    local mine, sum, images = {}, 0, ""
    for key, value in pairs(options) do mine[key] = value end
    -- Rex starts the plugin again when this changes. It follows Lua files only for `module`.
    for _, path in ipairs{ file, THIS_FILE } do
      local changed = io.open(path, "rb")
      local text = changed and changed:read("*a") or ""
      if changed then changed:close() end
      if path == file and shows_pictures(text) then
        images = "1"
      end
      for i = 1, #text do sum = (sum * 31 + text:byte(i)) % 4294967291 end
    end
    mine.module, mine.env = nil, { REXKIT_SOURCE = tostring(sum) }
    for key, value in pairs(options.env or {}) do mine.env[key] = value end
    mine.command = proxy and { proxy, "__internal", "picture-proxy", "--rex", program, "--root", root, "--file", file }
      or { "/usr/bin/env", "perl", "-e", LAUNCHER, program, root, file, images }
    options = mine
  end
  if source then source:close() end
  rex.plugin(options)
  return can and true or false
end

-- Offers one helper to every block with this kit, in place of one for each source. Call it once in
-- the whole configuration.
function kit.setup_runtime()
  local helper
  rex.action{
    name = RUNTIME,
    title = "RexKit: Start the Runtime",
    description = "Blocks do this themselves when they need live data.",
    run = function()
      if not (helper and helper:running()) then helper = start_helper({ rexkit_runtime = true }) end
    end,
  }
  rex.action{
    name = "rexkit_open_with",
    title = "Open With…",
    description = "Choose which block opens the file that is selected in the file browser.",
    run = function(ctx)
      local at = { session_id = ctx.session_id, block_id = ctx.block_id, method = "selected", args = {} }
      local reply = rex.call("block.method", at)
      local item = reply and ((reply.result or reply).items or {})[1]
      if not item then error("select a file in Rex's file browser first", 0) end
      local choices = {}
      for i, one in ipairs(kit.openers(item.mime or "application/octet-stream")) do
        choices[i] = { id = one.flavor, title = one.title, subtitle = one.flavor }
      end
      local flavor = rex.ui.pick{ title = "Open " .. item.name .. " with", items = choices }
      if not flavor then return end
      local kind = item.kind == "directory" and "directory" or "file"
      local _, err = rex.call("session.open_items", {
        session_id = ctx.session_id, opener = ctx.block_id, with = flavor,
        items = { { kind = kind, path = item.path, name = item.name } },
      })
      if err then error(tostring(err), 0) end
    end,
  }
end

---------------------------------------------------------------------------------------------------
-- In the block

-- Text that is the same for the same table. JSON's order of keys can change.
local function describe(value)
  if type(value) ~= "table" then return type(value) .. ":" .. tostring(value) end
  local parts = {}
  for key, item in pairs(value) do
    parts[#parts + 1] = tostring(key) .. "=" .. describe(item)
  end
  table.sort(parts)
  return "{" .. table.concat(parts, ",") .. "}"
end

local function whole_path(path)
  return path:find("^/") or path:find("^%a:[/\\]") or path:find("^\\\\")
end

local count = 0
local NEEDS_RUNTIME = "this needs the RexKit runtime. Install it with: rexkit runtime"
local function start(self, key, source, text, needed)
  count = count + 1
  local token = string.format("%s-%d-%d", key, count, math.floor(rex.time.now() * 1000))
  local job = rex.json.encode({ block = self.id, token = token, source = source })
  local live = { token = token, text = text, seen = rex.time.monotonic() }
  self.cache.rexkit_live[key] = live
  local function alone()
    local _, err = rex.call("client.action", { action = ACTION, args = { job = job } })
    return err and tostring(err)
  end
  -- The runtime if there is one, or else a helper for only this source.
  local _, missing = rex.call("client.action", { action = RUNTIME, args = {} })
  self.cache.rexkit_missing = missing and needed or nil
  if missing then return needed and NEEDS_RUNTIME or alone() end
  local tries = 0
  local function ask()
    if live.helper or self.cache.rexkit_live[key] ~= live then return end
    tries = tries + 1
    if tries > 20 then
      if needed then live.ended = rex.time.monotonic() else alone() end
      return
    end
    self:emit("rexkit_want", { token = token, job = job })
    self:after(0.25, ask)
  end
  self:after(0, ask)
end

-- Hands over the result of `kit.work`, once.
local function finish_work(self, key, result)
  local work = (self.cache.rexkit_work or {})[key]
  if not work then return end
  self.cache.rexkit_work[key] = nil
  if self.cache.rexkit_live then self.cache.rexkit_live[key] = nil end
  -- Later, so that the helper needn't wait for what the block does with it.
  if work.done then self:after(0, function() work.done(self, result) end) end
end

-- The names of the server's other hosts, without this computer. Not for `draw`.
function kit.hosts()
  local names, mine = {}, (rex.call("server.status", {}) or {}).host_id
  for _, one in ipairs((rex.call("hosts.list", {}) or {}).hosts or {}) do
    if not (mine and one.host_id == mine) then names[#names + 1] = one.label end
  end
  return names
end

-- The same, looked up every ten seconds.
local function all_hosts(self)
  local known, now = self.cache.rexkit_hosts, rex.time.monotonic()
  if not known or now - known.at > 10 then
    known = { at = now, names = kit.hosts() }
    self.cache.rexkit_hosts = known
  end
  return known.names
end

-- Starts what should run and doesn't, and forgets what shouldn't run. Its helper then stops.
local function keep_live(self, spec)
  local declared, sources = spec.live, {}
  if type(declared) == "function" then declared = declared(self) end
  -- A test hands over samples in place of what is really there.
  if os.getenv("REXKIT_TEST") then declared = nil end
  local where = {}
  for key, source in pairs(declared or {}) do
    if not source.host then sources[key] = source
    else
      local hosts = source.host
      if hosts == true then
        local here = {}
        for name, value in pairs(source) do if name ~= "host" then here[name] = value end end
        sources[key], hosts = here, all_hosts(self)
      elseif type(hosts) == "string" then
        hosts = { hosts }
      end
      for _, host in ipairs(hosts) do
        local at = key .. "@" .. host
        where[at] = { key = key, host = host }
        -- Without `command`, so that a runtime from before this doesn't run it on this computer.
        sources[at] = {
          host = host, every = source.every, timeout = source.timeout, restart = source.restart, pace = source.pace,
          there = { command = source.command, cwd = source.cwd, env = source.env },
        }
      end
    end
  end
  local works = self.cache.rexkit_work or {}
  for key, work in pairs(works) do sources[key] = work.source end
  local all = self.cache.rexkit_live or {}
  self.cache.rexkit_live = all
  for key in pairs(all) do
    if not sources[key] then all[key] = nil end
  end
  local now = rex.time.monotonic()
  -- Nobody could report while the computer slept, so that doesn't count as silence.
  local paused = now - (self.cache.rexkit_looked or now) > 5
  self.cache.rexkit_looked = now
  for key, source in pairs(sources) do
    local live, text = all[key], describe(source)
    local restart = source.restart == nil and 5 or source.restart
    if live and paused then live.seen = now end
    local gone = live and live.shared and RUNTIME_GONE or GONE
    local due = live and live.ended and restart and now >= live.ended + restart
    if works[key] and live and now > live.seen + gone then
      -- Not again, because it may have done half of its work.
      finish_work(self, key, { code = -1, error = "the background work stopped" })
    elseif not live or live.text ~= text or due or (not live.ended and now > live.seen + gone) then
      local failed = source.there and not (source.there.command and source.every) and "a source with `host` needs `command` and `every`"
      if failed then
        all[key] = { text = text }
      else
        failed = start(self, key, source, text, source.agents or spec.requires_runtime)
      end
      all[key].from = where[key]
      if failed then
        all[key].ended = now
        local hint = "can't start background work: " .. failed
        if works[key] then
          finish_work(self, key, { code = -1, error = hint })
        elseif spec.on_live then
          local from = where[key] or { key = key }
          spec.on_live(self, from.key, { ended = -1, error = hint, host = from.host })
        end
      end
    end
  end
end

-- Looks at `live` again now. Call it after a change to what `live` returns.
function kit.refresh(self)
  if self.cache.rexkit_refresh then self.cache.rexkit_refresh() end
end

-- Writes to a live program that has `stdin = true`.
function kit.write(self, key, text)
  local live = (self.cache.rexkit_live or {})[key]
  if live and not live.ended then
    self:emit("rexkit_write", { token = live.token, text = text })
  end
end

-- Runs slow work outside the block, and calls `done(self, result)` once it ends, however long it takes
-- and however much it prints. `result` has `text`, `code`, and `error` if it failed. `job` has either
-- `command`, a program with its arguments, or `lua`, Lua code as text, which gets `args` as `rex.args`. It
-- can also have `cwd`, `env`, `timeout` in seconds, and `progress(self, text)` for what it prints
-- meanwhile.
-- Returns a table with `cancel()`, after which `done` isn't called, and `running()`. Not for `draw`.
function kit.work(self, job, done)
  if not self.cache.rexkit_refresh then error("kit.work needs a block made with kit.block", 2) end
  local command = job.command
  if job.lua then
    command = { rex_program(), "do", "--autostart=false", "-e", job.lua }
    if next(job.args or {}) then
      command[6], command[7] = "--args", rex.json.encode(job.args)
    end
  end
  if type(command) ~= "table" then error("kit.work needs `command` or `lua`", 2) end
  count = count + 1
  local key = "rexkit work " .. count
  local works = self.cache.rexkit_work or {}
  self.cache.rexkit_work = works
  works[key] = {
    done = done,
    progress = job.progress,
    source = {
      work = true, restart = false, command = command, cwd = job.cwd, env = job.env,
      timeout = job.timeout, progress = job.progress ~= nil,
    },
  }
  kit.refresh(self)
  return {
    running = function() return works[key] ~= nil end,
    cancel = function()
      local live = works[key] and (self.cache.rexkit_live or {})[key]
      works[key] = nil
      if live then
        self.cache.rexkit_live[key] = nil
        self:emit("rexkit_stop", { token = live.token })
      end
    end,
  }
end

-- Shows a picture in Rex's viewer beside the block, or several to step through. The next call uses the
-- same pane. Each path has to be whole, or start with `~`. `options` can have `side` ("right", "left",
-- "above", "below"), `ratio` for the picture's share of the space, `index` of the first one to show, and
-- `focus`. Returns the pane's block ID, or nil and an error message. Not for `draw`.
function kit.show_image(self, images, options)
  options = options or {}
  if type(images) == "string" then images = { images } end
  local items, index = {}, options.index or 1
  for i, path in ipairs(images) do
    local home = os.getenv("HOME") or os.getenv("USERPROFILE")
    if home and path:find("^~[/\\]") then path = home .. path:sub(2) end
    if not whole_path(path) then return nil, "this needs the whole path: " .. path end
    items[i] = { kind = "file", path = path, name = path:match("[^/\\]+$") }
  end
  if not items[index] then return nil, "there is no picture to show" end
  local file, missing = io.open(items[index].path, "rb")
  if not file then return nil, tostring(missing) end
  file:close()

  local session_id, blocks = find_session(self.id)
  if not session_id then return nil, "the block isn't in a session" end
  local function show(block_id)
    return rex.call("block.method", {
      session_id = session_id, block_id = block_id, method = "open",
      args = { items = items, index = index - 1 },
    })
  end
  for _, block in ipairs(blocks) do
    if block.block_id == self.cache.rexkit_viewer and show(block.block_id) then
      if options.focus then
        rex.call("session.focus_block", { session_id = session_id, block_id = block.block_id })
      end
      return block.block_id
    end
  end

  local side, ratio = options.side or "right", options.ratio or 0.5
  local before = side == "left" or side == "above"
  local made, err = rex.call("session.new_split", {
    session_id = session_id,
    anchor_id = self.id,
    direction = (side == "above" or side == "below") and "vertical" or "horizontal",
    side = before and "before" or "after",
    ratio = before and ratio or 1 - ratio,
    focus = options.focus or false,
    layout = { block = {
      flavor = "com.superlogical.viewer.file", options = { path = items[index].path },
    } },
  })
  if not made then return nil, tostring(err) end
  local viewer = made.block_ids[1]
  self.cache.rexkit_viewer = viewer
  if #items > 1 then
    local ok, problem = show(viewer)
    if not ok then return nil, tostring(problem) end
  end
  return viewer
end

-- Opens files beside the block, as Rex's file browser does: in the block that takes their type, or in
-- the one that `options.with` names, such as one of the `kit.openers`. `options` can also have `index`, the
-- one to show first, and `direction`, "horizontal" or "vertical". Returns the new pane's block ID and its
-- flavor, or nil and an error message. Not for `draw`.
function kit.open(self, paths, options)
  options = options or {}
  if type(paths) == "string" then paths = { paths } end
  local items = {}
  for i, path in ipairs(paths) do
    local home = os.getenv("HOME") or os.getenv("USERPROFILE")
    if home and path:find("^~[/\\]") then path = home .. path:sub(2) end
    local file, missing = rex.fs.stat(path)
    if not file then return nil, tostring(missing) end
    items[i] = { kind = file.kind == "directory" and "directory" or "file", path = path }
  end
  local reply, err = rex.call("session.open_items", {
    session_id = find_session(self.id), opener = self.id, items = items, with = options.with,
    index = (options.index or 1) - 1, direction = options.direction,
  })
  if not reply then return nil, tostring(err) end
  return reply.block_id, reply.flavor
end

-- The marks by which the kitty graphics protocol numbers rows and columns.
local MARKS = {}
for code in (
  "0305 030D 030E 0310 0312 033D 033E 033F 0346 034A 034B 034C 0350 0351 0352 0357 "
  .. "035B 0363 0364 0365 0366 0367 0368 0369 036A 036B 036C 036D 036E 036F 0483 0484 "
  .. "0485 0486 0487 0592 0593 0594 0595 0597 0598 0599 059C 059D 059E 059F 05A0 05A1 "
  .. "05A8 05A9 05AB 05AC 05AF 05C4 0610 0611 0612 0613 0614 0615 0616 0617 0657 0658 "
  .. "0659 065A 065B 065D 065E 06D6 06D7 06D8 06D9 06DA 06DB 06DC 06DF 06E0 06E1 06E2 "
  .. "06E4 06E7 06E8 06EB 06EC 0730 0732 0733 0735 0736 073A 073D 073F 0740 0741 0743 "
  .. "0745 0747 0749 074A 07EB 07EC 07ED 07EE 07EF 07F0 07F1 07F3 0816 0817 0818 0819 "
  .. "081B 081C 081D 081E 081F 0820 0821 0822 0823 0825 0826 0827 0829 082A 082B 082C "
  .. "082D 0951 0953 0954 0F82 0F83 0F86 0F87 135D 135E 135F 17DD 193A 1A17 1A75 1A76 "
  .. "1A77 1A78 1A79 1A7A 1A7B 1A7C 1B6B 1B6D 1B6E 1B6F 1B70 1B71 1B72 1B73 1CD0 1CD1 "
):gmatch("%x+") do MARKS[#MARKS + 1] = utf8.char(tonumber(code, 16)) end

-- The size of a cell in pixels, once Rex has said it.
local function cell(self)
  local size = self.cache.rexkit_cell
  if not size or rex.time.monotonic() - size.asked > 5 then
    self.cache.rexkit_cell = { wide = size and size.wide or 14, tall = size and size.tall or 28, asked = rex.time.monotonic() }
    self:after(0, function()
      local session_id = self.cache.rexkit_session or find_session(self.id)
      self.cache.rexkit_session = session_id
      local reply = session_id and rex.call("block.method", {
        session_id = session_id, block_id = self.id, method = "size", args = {},
      })
      reply = reply and (reply.result or reply)
      if not reply then self.cache.rexkit_session = nil return end
      local now = self.cache.rexkit_cell
      if (reply.cell_width_px or 0) > 0 and (reply.cell_height_px or 0) > 0
        and (now.wide ~= reply.cell_width_px or now.tall ~= reply.cell_height_px) then
        now.wide, now.tall = reply.cell_width_px, reply.cell_height_px
        self:redraw()
      end
    end)
  end
  return self.cache.rexkit_cell
end

-- The columns and rows for a picture of that shape in that space.
local function fit(self, wide, tall, width, height)
  local size = cell(self)
  local shape = wide / tall * size.tall / size.wide
  local columns = math.max(1, math.min(width, math.floor(height * shape + 0.5)))
  return columns, math.max(1, math.min(height, math.floor(columns / shape + 0.5)))
end

local function picture_id(...)
  local id, name = 0, table.concat({ ... }, " ")
  for i = 1, #name do id = (id * 31 + name:byte(i)) % 16777213 end
  return id + 1
end

-- Says what to send for a picture, and returns the text that stands for it: a line for each row.
local cells_of = {}
local function place(self, id, png, columns, rows, old, group, back)
  local wanted, problem = io.open(os.getenv("REXKIT_IMAGES") .. "/" .. id, "wb")
  if not wanted then return nil, tostring(problem) end
  wanted:write(columns, " ", rows, " ", old or 0, " ", group or "-", " ", self.cache.rexkit_behind or 0, " ", png)
  wanted:close()
  local lines, style = {}, rex.tui.style{ fg = string.format("#%06x", id), bg = back }
  for row = 1, rows do
    local name = columns .. " " .. row
    if not cells_of[name] then
      local cells = {}
      for column = 1, columns do cells[column] = "\239\191\189" .. MARKS[row] .. MARKS[column] end
      cells_of[name] = table.concat(cells)
    end
    lines[row] = style(cells_of[name])
  end
  return lines
end

-- The width and height that a PNG file says it has.
local function png_size(path)
  local data = io.open(path, "rb")
  local head = data and data:read(24) or ""
  if data then data:close() end
  if #head == 24 and head:sub(1, 4) == "\137PNG" then return string.unpack(">I4I4", head, 17) end
end

-- Where in the block, and how much space there is.
local function space(frame, at)
  at = at or {}
  local x, y = at.x or 1, at.y or 1
  return x, y, math.min(at.width or frame.width - x + 1, #MARKS), math.min(at.height or frame.height - y + 1, #MARKS)
end
local NO_PICTURES = "this Rex can't show pictures in a block"

-- Gets a picture ready for `kit.image`: a file that says what to send, and the text that stands for it.
local prepare
-- Makes a PNG of another kind of picture, and goes on with that.
local function convert(self, path, picture)
  local out = os.tmpname()
  local script = "if command -v sips >/dev/null; then sips -s format png -Z 2000 \"$1\" --out \"$2\" >/dev/null; "
    .. "else convert \"$1[0]\" -resize '2000x2000>' \"png:$2\"; fi"
  local command = { "/bin/sh", "-c", script, "rexkit", path, out }
  kit.work(self, { command = command, timeout = 60 }, function(_, result)
    picture.converting = nil
    if result.error then picture.error = result.error else picture.png = out end
    prepare(self, path, picture)
  end)
end

function prepare(self, path, picture)
  picture.checked = rex.time.monotonic()
  local before = tostring(picture.lines) .. tostring(picture.error)
  local function done(problem)
    if problem then picture.error, picture.lines = problem, nil end
    if tostring(picture.lines) .. tostring(picture.error) ~= before then self:redraw() end
  end
  local file, missing = rex.fs.stat(path)
  if not file then return done(tostring(missing)) end
  local version = tostring(file.size) .. " " .. tostring(file.mtime)
  if picture.version ~= version then
    picture.version, picture.old, picture.png, picture.wide, picture.key = version, picture.id, nil, nil, nil
    picture.error = nil
    local data = io.open(path, "rb")
    local start = data and data:read(8)
    if data then data:close() end
    if start == "\137PNG\r\n\26\n" then
      picture.png = path
    elseif WINDOWS then
      picture.error = NO_PICTURES -- converting needs programs that Windows doesn't have
    else
      picture.converting = true
      convert(self, path, picture)
    end
  end
  if picture.converting or not picture.png then return done() end
  if not picture.wide then
    picture.wide, picture.tall = png_size(picture.png)
    if not picture.wide then return done("it isn't a picture") end
  end
  local columns, rows = fit(self, picture.wide, picture.tall, picture.width, picture.height)
  local key = columns .. " " .. rows
  if picture.key ~= key then
    local id = picture_id(self.id, path, picture.version)
    local lines, problem = place(self, id, picture.png, columns, rows, picture.old)
    if not lines then return done(problem) end
    picture.key, picture.id, picture.columns, picture.rows, picture.lines = key, id, columns, rows, lines
  end
  done()
end

-- Draws a picture inside the block, in `draw`. `at` has `x`, `y`, `width` and `height` in cells, or the whole
-- frame without it. The picture keeps its shape. Returns the columns and rows that it takes, or nil and
-- why not, such as "loading". This needs `kit.plugin` in init.lua.
function kit.image(self, frame, path, at)
  if not os.getenv("REXKIT_IMAGES") then return nil, NO_PICTURES end
  local x, y, width, height = space(frame, at)
  if width < 1 or height < 1 then return nil, "there is no space" end
  local all = self.cache.rexkit_images or {}
  self.cache.rexkit_images = all
  local picture = all[path] or { checked = 0 }
  all[path] = picture
  -- Not here, because `draw` can't use the disk. Now and then again, in case the file has changed.
  if picture.width ~= width or picture.height ~= height or rex.time.monotonic() - picture.checked > 2 then
    picture.width, picture.height, picture.checked = width, height, rex.time.monotonic()
    self:after(0, function() prepare(self, path, picture) end)
  end
  if picture.error then return nil, picture.error end
  if not picture.lines then return nil, "loading" end
  for row, line in ipairs(picture.lines) do
    if row <= height then frame:print(x, y + row - 1, line) end
  end
  return picture.columns, math.min(picture.rows, height)
end

-- Takes the frames out of a GIF, or another animated picture, or a video. It prints the seconds of each one.
local FRAMES = [==[
path=$1 out=$2 most=$3 fps=$4 from=$5 seconds=$6
if [ -x /usr/bin/osascript ] && /usr/bin/osascript -l JavaScript -e '
ObjC.import("Foundation"); ObjC.import("ImageIO"); ObjC.import("CoreMedia");
function run(a) {
  const [path, out, most, fps, from, seconds] = [a[0], a[1], +a[2], +a[3], +a[4], +a[5]];
  const url = $.NSURL.fileURLWithPath(path), stdout = $.NSFileHandle.fileHandleWithStandardOutput;
  let n = 0;
  function save(image, time) {
    const to = $.CGImageDestinationCreateWithURL($.NSURL.fileURLWithPath(out + n++ + ".png"), $("public.png"), 1, $());
    $.CGImageDestinationAddImage(to, image, $());
    if (!$.CGImageDestinationFinalize(to)) throw new Error("no space for the frames");
    stdout.writeData($(time.toFixed(3) + "\n").dataUsingEncoding(4));
  }
  const source = $.CGImageSourceCreateWithURL(url, $());
  const count = $.CGImageSourceGetCount(source);
  if (count > 0) {
    const small = $({ kCGImageSourceThumbnailMaxPixelSize: most, kCGImageSourceCreateThumbnailFromImageAlways: true });
    let at = 0, held = 0, first = -1;
    for (let i = 0; i < count && at < from + seconds; i++) {
      const all = ObjC.deepUnwrap(ObjC.castRefToObject($.CGImageSourceCopyPropertiesAtIndex(source, i, $()))) || {};
      const its = all["{GIF}"] || all["{PNG}"] || all["{WebP}"] || all["{HEICS}"] || {};
      let time = its.UnclampedDelayTime || its.DelayTime || 0;
      if (time < 0.015) time = 0.1;
      at += time;
      if (at <= from) continue;
      if (first < 0) first = i;
      held += time;
      if (held < 0.999 / fps && i < count - 1) continue;
      save($.CGImageSourceCreateThumbnailAtIndex(source, first, small), held);
      held = 0; first = -1;
    }
    return;
  }
  $.NSBundle.bundleWithPath("/System/Library/Frameworks/AVFoundation.framework").load;
  ObjC.import("AVFoundation");
  const video = $.NSClassFromString("AVURLAsset").URLAssetWithURLOptions(url, $());
  const end = Math.min(from + seconds, $.CMTimeGetSeconds(video.duration));
  const reader = $.NSClassFromString("AVAssetImageGenerator").assetImageGeneratorWithAsset(video);
  reader.appliesPreferredTrackTransform = true;
  reader.maximumSize = { width: most, height: most };
  reader.requestedTimeToleranceBefore = reader.requestedTimeToleranceAfter = $.CMTimeMake(1, 60);
  for (let i = 0; from + i / fps < end; i++) {
    const image = reader.copyCGImageAtTimeActualTimeError($.CMTimeMakeWithSeconds(from + i / fps, 600), $(), $());
    if (image) save(image, 1 / fps);
  }
  if (!n) throw new Error("no frames");
}' "$path" "$out" "$most" "$fps" "$from" "$seconds" 2>/dev/null; then exit 0; fi
command -v ffmpeg >/dev/null || { echo "can't read it. ffmpeg would help: it knows more kinds of video" >&2; exit 1; }
ffmpeg -nostdin -v error -ss "$from" -t "$seconds" -i "$path" -start_number 0 \
  -vf "fps=$fps,scale='min($most,iw)':-2" "${out}%d.png" || exit 1
i=0; while [ -f "$out$i.png" ]; do awk "BEGIN { print 1 / $fps }"; i=$((i + 1)); done
]==]

-- Plays a GIF or a video inside the block, in `draw`, without its sound. It takes `at` and returns the same as
-- `kit.image`. `at` can also have `fps` (12 unless you say so), `from` and `seconds` for the part to play (the
-- first 10 seconds), `paused`, and `once = true` to stop at the end. It needs macOS, or `ffmpeg`.
function kit.play(self, frame, path, at)
  if WINDOWS or not os.getenv("REXKIT_IMAGES") then return nil, NO_PICTURES end
  at = at or {}
  local x, y, width, height = space(frame, at)
  if width < 1 or height < 1 then return nil, "there is no space" end
  local fps, from, seconds = math.min(at.fps or 12, 30), at.from or 0, at.seconds or 10
  local name = table.concat({ path, fps, from, seconds }, " ")
  local clips = self.cache.rexkit_clips or {}
  self.cache.rexkit_clips = clips
  local clip, now = clips[name], rex.time.monotonic()
  if not clip then
    clip = { times = {}, length = 0, at = 0, looked = now, shown = {} }
    clips[name] = clip
    clip.id = picture_id(self.id, "clip", name)
    clip.files = os.getenv("REXKIT_IMAGES") .. "/clip" .. clip.id .. "-"
    local function take(_, text)
      for time in text:gmatch("[%d.]+") do
        clip.times[#clip.times + 1] = tonumber(time)
        clip.length = clip.length + tonumber(time)
      end
      self:redraw()
    end
    self:after(0, function()
      -- Not more than the block can show, because each frame has to reach the screen in time.
      local most = math.min(960, math.max(width * cell(self).wide, height * cell(self).tall))
      kit.work(self, {
        command = { "/bin/sh", "-c", FRAMES, "rexkit", path, clip.files, tostring(math.floor(most)), tostring(fps),
          tostring(from), tostring(seconds) },
        timeout = 300, progress = take,
      }, function(_, result)
        clip.ready = true
        if #clip.times == 0 then clip.error = result.error or "it has no frames" end
        self:redraw()
      end)
    end)
  end
  if clip.error then return nil, clip.error end
  if #clip.times == 0 then return nil, "loading" end

  -- The time goes on only while it's on the screen.
  if not at.paused then clip.at = clip.at + math.min(now - clip.looked, 1) end
  clip.looked = now
  local whole = clip.ready and not at.once
  if clip.at >= clip.length then clip.at = whole and clip.at % clip.length or clip.length end
  local index, left = 1, clip.at
  while index < #clip.times and left >= clip.times[index] do
    left, index = left - clip.times[index], index + 1
  end
  local moves = #clip.times > 1 and not at.paused and not (at.once and clip.ready and clip.at >= clip.length)
  if moves and not clip.timer then
    clip.timer = self:after(math.max(0.01, clip.times[index] - left), function()
      clip.timer = nil
      self:redraw()
    end)
  end

  local png = clip.files .. index - 1 .. ".png"
  if not clip.wide then
    clip.wide, clip.tall = png_size(png)
    if not clip.wide then return nil, "loading" end
  end
  local columns, rows = fit(self, clip.wide, clip.tall, width, height)
  local key = index .. " " .. columns .. " " .. rows
  if not clip.shown[key] then
    clip.shown[key] = place(self, (clip.id + index) % 16777214 + 1, png, columns, rows, 0, "clip" .. clip.id)
  end
  if not clip.shown[key] then return nil, "it can't be shown" end
  for row, line in ipairs(clip.shown[key]) do frame:print(x, y + row - 1, line) end
  return columns, rows
end

local function xml(text)
  return (tostring(text):gsub("[%z\1-\8\11\12\14-\31]", ""):gsub("[&<>\"']", {
    ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;",
  }))
end
local function attributes(list)
  local text = {}
  for _, one in ipairs(list) do
    if one[2] ~= nil then text[#text + 1] = one[1] .. '="' .. xml(one[2]) .. '"' end
  end
  return table.concat(text, " ")
end

-- What macOS makes a picture with takes neither italics nor most weights. So this gets the shapes of the
-- letters from the system: for each one its width and its outline, in thousandths of the font's size.
local LETTERS = [==[
ObjC.import("AppKit");
function run(a) {
  const manager = $.NSFontManager.sharedFontManager, out = [];
  for (let k = 0; k + 3 < a.length; k += 4) {
    const [family, weight, italic, letters] = [a[k], +a[k + 1], a[k + 2] == "1", Array.from(a[k + 3])];
    const heavy = [0, 2, 3, 3, 5, 6, 8, 9, 11, 12][Math.round(weight / 100)] || 5;
    let font = null, unit = 1;
    for (const name of family.split(",").map((one) => one.trim())) {
      // The system's font has another cut for small text.
      const small = name == "system text", system = small || name == "system";
      if (small) unit = 1000 / 16;
      font = system ? $.NSFont.systemFontOfSizeWeight(1000 / unit, [0, -0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62][Math.round(weight / 100)] || 0)
        : manager.fontWithFamilyTraitsWeightSize(name, italic ? 1 : 0, heavy, 1000);
      if (!font.isNil()) break;
    }
    if (font.isNil()) font = $.NSFont.systemFontOfSize(1000);
    if (italic) font = manager.convertFontToHaveTrait(font, 1);
    out.push("font\t" + a.slice(k, k + 3).join("\t"));
    for (const letter of letters) {
      const storage = $.NSTextStorage.alloc.init, layout = $.NSLayoutManager.alloc.init;
      storage.replaceCharactersInRangeWithString($.NSMakeRange(0, 0), letter);
      storage.addAttributeValueRange("NSFont", font, $.NSMakeRange(0, storage.length));
      storage.fixAttributesInRange($.NSMakeRange(0, storage.length));
      layout.addTextContainer($.NSTextContainer.alloc.init); storage.addLayoutManager(layout);
      const its = storage.attributeAtIndexEffectiveRange("NSFont", 0, $()), glyph = layout.CGGlyphAtIndex(0);
      const path = $.NSBezierPath.bezierPath;
      path.moveToPoint($.NSMakePoint(0, 0));
      path.appendBezierPathWithCGGlyphInFont(glyph, its);
      let d = "";
      for (const line of ObjC.unwrap(path.description).split("\n")) {
        const to = line.match(/^\s*([-\d. ]*)\s*(moveto|lineto|curveto|closepath)/);
        if (to) d += { moveto: "M", lineto: "L", curveto: "C", closepath: "Z" }[to[2]] + to[1].trim().split(/\s+/).map((n) => n && Math.round(+n * unit)).join(" ");
      }
      out.push(letter + "\t" + Math.round(its.advancementForCGGlyph(glyph).width * unit) + "\t" + d);
    }
  }
  return out.join("\n");
}
]==]
local MAC = io.open("/usr/bin/osascript", "rb")
if MAC then MAC:close() end
local FIRST = ""
for code = 32, 126 do FIRST = FIRST .. string.char(code) end
local letters_of, letters_wanted, letter_count = {}, {}, 0

local function split_letters(text)
  local list = {}
  for letter in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do list[#list + 1] = letter end
  return list
end

-- The letters of a font, by what `Canvas:text` was asked for.
local function font_of(o)
  local weight = tonumber(o.weight) or o.weight == "bold" and 700 or 400
  local name = o.font or (o.size or 14) < 20 and "system text" or "system"
  local key = table.concat({ name, weight, o.italic and 1 or 0 }, "\t")
  if not letters_of[key] then letters_of[key], letters_wanted[key] = {}, { FIRST } end
  return letters_of[key], key
end

-- How wide the text is, and which letters are missing. Without the system's help, it's a guess.
local function measure(list, o)
  local size, width, ready = o.size or 14, 0, true
  if not MAC then return #list * size * 0.55, true end
  local font, key = font_of(o)
  for _, letter in ipairs(list) do
    local shape = font[letter]
    if not shape then
      ready = false
      local wanted = letters_wanted[key] or {}
      letters_wanted[key] = wanted
      if not wanted[letter] then
        wanted[letter] = true
        wanted[#wanted + 1] = letter
      end
    end
    width = width + (shape and shape.width or 550) * size / 1000
  end
  return width, ready
end

local function get_letters()
  local command = { "/usr/bin/osascript", "-l", "JavaScript", "-e", LETTERS }
  local asked = letters_wanted
  letters_wanted = {}
  for key, letters in pairs(asked) do
    local font, weight, italic = key:match("^(.*)\t(.-)\t(.-)$")
    command[#command + 1], command[#command + 2] = font, weight
    command[#command + 1], command[#command + 2] = italic, table.concat(letters)
  end
  if #command == 5 then return end
  local result, failed = rex.exec(command, { timeout = 10 })
  local font
  for line in (result and result.stdout or ""):gmatch("[^\n]+") do
    local key = line:match("^font\t(.*)$")
    local letter, width, path = line:match("^(.-)\t(%-?%d+)\t(.*)$")
    if key then font = letters_of[key]
    elseif letter and font then
      letter_count = letter_count + 1
      font[letter] = { width = tonumber(width), path = path, id = "g" .. letter_count }
    end
  end
  -- Not again, if it didn't work.
  for key, letters in pairs(asked) do
    for _, letter in ipairs(split_letters(table.concat(letters))) do
      letters_of[key][letter] = letters_of[key][letter] or { width = 550 }
    end
  end
  return not result and tostring(failed) or result.code ~= 0 and result.stderr or nil
end

-- Turns what a canvas has into a picture. Fast enough to do it here, in a callback.
local PAINT = [[
if command -v sips >/dev/null; then sips -s format png "$1" --out "$2" >/dev/null
elif command -v rsvg-convert >/dev/null; then rsvg-convert "$1" -o "$2"
elif command -v convert >/dev/null; then convert -background none "$1" "png:$2"
else echo "this needs rsvg-convert or ImageMagick" >&2; exit 1; fi]]
local function paint(self, page)
  page.waits = nil
  if next(letters_wanted) then
    local problem = get_letters()
    if problem then rex.log("warn", "RexKit can't read the fonts: " .. problem) end
    self:redraw()
    return
  end
  if page.svg == page.want then return end
  local want, began = page.want, rex.time.monotonic()
  page.turn = (page.turn or 0) % 1000 + 1
  local files = os.getenv("REXKIT_IMAGES") .. "/page" .. page.id .. "-"
  local source, png = files .. "0.svg", files .. page.turn % 3 .. ".png"
  local file, problem = io.open(source, "wb")
  if file then
    file:write(want)
    file:close()
    local result, failed = rex.exec({ "/bin/sh", "-c", PAINT, "rexkit", source, png }, { timeout = 10 })
    problem = not result and tostring(failed) or result.code ~= 0 and result.stderr or not png_size(png) and "it can't be drawn"
  end
  page.svg, page.error = want, problem or nil
  if not problem then
    if page.last then os.remove(os.getenv("REXKIT_IMAGES") .. "/" .. page.last) end
    page.last = page.showing
    page.showing = (page.id + page.turn) % 16777214 + 1
    page.lines, page.error = place(self, page.showing, png, page.columns, page.rows, 0, "page" .. page.id, page.back)
  end
  page.took, page.painted = rex.time.monotonic() - began, rex.time.monotonic()
  self:redraw()
end

-- Makes a picture as large as the block. What doesn't fit its shape is cut off, not squeezed.
local FILL = [[
if [ "$1" = - ]; then /bin/sh -c "$6" rexkit "$2" "$3"; exit; fi
command -v sips >/dev/null || { convert "$1[0]" -resize "$4x$5^" -gravity center -extent "$4x$5" "png:$3"; exit; }
set -- "$1" "$3" "$4" "$5" $(sips -g pixelWidth -g pixelHeight "$1" | awk '/pixel/ { print $2 }')
[ -n "$6" ] || { echo "it isn't a picture" >&2; exit 1; }
if [ $(($5 * $4)) -gt $(($6 * $3)) ]; then size="--resampleHeight $4"; else size="--resampleWidth $3"; fi
sips -s format png $size "$1" --out "$2" >/dev/null && sips -c "$4" "$3" "$2" >/dev/null]]

-- Puts a picture behind the whole block, in `draw`, before anything else: a file, or SVG as text, which is
-- stretched to the block. The text of the block and its canvases are on top, and let it through where they
-- have no fill. nil takes it away. It's behind the next picture or canvas that changes, so it needs one.
-- Returns whether it's there, and if not, why.
function kit.background(self, frame, picture)
  if WINDOWS or not os.getenv("REXKIT_IMAGES") then return false, NO_PICTURES end
  if not picture then self.cache.rexkit_behind, self.cache.rexkit_back = nil, nil return true end
  local size = cell(self)
  local columns, rows = frame.width, frame.height -- `frame` is only for now
  local wide, tall = columns * size.wide, rows * size.tall
  local key = table.concat({ wide, tall, columns, picture }, " ")
  local back = self.cache.rexkit_back
  if back and back.key == key then return back.ready or false, back.error or "loading" end
  back = { key = key }
  self.cache.rexkit_back = back
  self:after(0.05, function()
    if self.cache.rexkit_back ~= back then return end -- the size still changes
    local id = picture_id(self.id, "back", key)
    local files = os.getenv("REXKIT_IMAGES") .. "/back" .. id
    local drawn = picture:find("^%s*<svg") ~= nil
    if drawn then
      local file = io.open(files .. ".svg", "wb")
      if file then file:write(picture) file:close() end
    end
    local result, failed = rex.exec({ "/bin/sh", "-c", FILL, "rexkit", drawn and "-" or picture, files .. ".svg", files .. ".png",
      tostring(wide), tostring(tall), PAINT }, { timeout = 10 })
    if not result or result.code ~= 0 or not png_size(files .. ".png") then
      back.error = result and result.stderr or tostring(failed)
    else
      local file = io.open(os.getenv("REXKIT_IMAGES") .. "/" .. id, "wb")
      if file then file:write(columns, " ", rows, " ", files, ".png") file:close() end
      back.ready, self.cache.rexkit_behind = true, id
    end
    self:redraw()
  end)
  return false, "loading"
end

local Canvas = {}
Canvas.__index = Canvas

-- `o` can have `fill`, `radius`, `stroke`, `stroke_width` and `opacity`.
function Canvas:rect(x, y, width, height, o)
  o = o or {}
  if x <= 0 and y <= 0 and x + width >= self.width and y + height >= self.height and not self.block.cache.rexkit_behind
    and not o.radius and not o.opacity and (o.fill or ""):find("^#%x%x%x%x%x%x$") then
    -- The cells below get it too. Rex can go on with their color in the space around the block.
    self.back = o.fill
  end
  return self:svg("<rect " .. attributes{ { "x", x }, { "y", y }, { "width", math.max(0, width) }, { "height", math.max(0, height) },
    { "rx", o.radius }, { "fill", o.fill or "none" }, { "stroke", o.stroke }, { "stroke-width", o.stroke_width },
    { "opacity", o.opacity } } .. "/>")
end

function Canvas:circle(x, y, radius, o)
  return self:rect(x - radius, y - radius, radius * 2, radius * 2, {
    radius = radius, fill = o and o.fill, stroke = o and o.stroke, stroke_width = o and o.stroke_width, opacity = o and o.opacity,
  })
end

-- `y` is the line that the letters stand on. `o` can have `font`, or several with commas between them, `size`,
-- `weight` (100 to 900), `italic`, `fill`, `align` ("left", "center", "right"), `opacity`, and `width`, after
-- which the text is cut off. Without a `font`, it's the system's own.
function Canvas:text(x, y, text, o)
  o = o or {}
  local size, fill, list = o.size or 14, o.fill or "#000000", split_letters(tostring(text))
  local width, ready = measure(list, o)
  self.unready = self.unready or not ready
  if o.width and width > o.width then
    list[#list + 1] = "…"
    while #list > 1 and width > o.width do
      table.remove(list, #list - 1)
      width, ready = measure(list, o)
      self.unready = self.unready or not ready
    end
  end
  local font = MAC and font_of(o)
  if not font then
    return self:svg("<text " .. attributes{ { "x", x }, { "y", y }, { "font-family", o.font or "sans-serif" }, { "font-size", size },
      { "font-weight", o.weight }, { "font-style", o.italic and "italic" or nil }, { "fill", fill },
      { "text-anchor", ({ center = "middle", right = "end" })[o.align] }, { "opacity", o.opacity } }
      .. ">" .. xml(table.concat(list)) .. "</text>")
  end
  local parts, at = {}, 0
  for _, letter in ipairs(list) do
    local shape = font[letter] or {}
    if #(shape.path or "") > 6 then
      if not self.shapes[shape.id] then
        self.shapes[shape.id] = true
        self.shapes[#self.shapes + 1] = '<path id="' .. shape.id .. '" d="' .. shape.path .. '"/>'
      end
      parts[#parts + 1] = '<use xlink:href="#' .. shape.id .. '" x="' .. at .. '"/>'
    elseif #letter > 2 and shape.path then
      -- An emoji has no outline.
      parts[#parts + 1] = '<text transform="translate(' .. at .. ' 0) scale(1 -1)" font-size="1000">' .. letter .. "</text>"
    end
    at = at + (shape.width or 550)
  end
  local start = x - (o.align == "center" and width / 2 or o.align == "right" and width or 0)
  return self:svg(string.format('<g transform="translate(%.2f %.2f) scale(%.5f %.5f)" ', start, y, size / 1000, -size / 1000)
    .. attributes{ { "fill", fill }, { "opacity", o.opacity } } .. ">" .. table.concat(parts) .. "</g>")
end

-- How wide a text will be, with the same `o`. It's a guess until the font has been read.
function Canvas:measure(text, o)
  local width, ready = measure(split_letters(tostring(text)), o or {})
  self.unready = self.unready or not ready
  return width
end

-- Adds SVG as it is, for all that has no function here: gradients, paths, turned text.
function Canvas:svg(text)
  self.parts[#self.parts + 1] = text
  return self
end

-- A place that can be clicked. It shows nothing itself. `run(self, x, y)` gets the block, and where on the
-- canvas the click was, to within a cell.
function Canvas:button(x, y, width, height, run)
  self.buttons[#self.buttons + 1] = { x = x, y = y, width = width, height = height, run = run }
  return self
end

-- Puts it on the screen. Returns the columns and rows, or nil and why not, such as "loading".
function Canvas:show()
  local page, block = self.page, self.block
  local size = cell(block)
  page.want = "<!-- " .. (block.cache.rexkit_behind or 0) .. " -->" .. string.format('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" '
    .. 'width="%d" height="%d" viewBox="0 0 %g %g">', self.columns * size.wide, self.rows * size.tall, self.width, self.height)
    .. "<defs>" .. table.concat(self.shapes) .. "</defs>" .. table.concat(self.parts, "\n") .. "</svg>"
  page.buttons, page.canvas, page.back = self.buttons, self, self.back
  if page.columns ~= self.columns or page.rows ~= self.rows then page.lines = nil end
  page.columns, page.rows = self.columns, self.rows
  page.seen = rex.time.monotonic()
  if (page.svg ~= page.want or self.unready) and not page.waits then
    -- With a rest, so that a canvas that always changes leaves time for the keys.
    local rest = page.painted and page.painted + math.max(0.03, page.took) - page.seen or 0
    page.waits = block:after(math.max(0, rest), function() paint(block, page) end)
  end
  if not page.lines then return nil, page.error or "loading" end
  for row, line in ipairs(page.lines) do self.frame:print(self.x, self.y + row - 1, line) end
  return self.columns, self.rows
end

-- A place in the block to draw on freely, in `draw`: any font and size, round corners, colors, buttons. Its
-- `width` and `height` are in points. A cell is 8 points wide, and usually 16 tall. `at` is as for
-- `kit.image`, and with several canvases in one block, each needs its own `name`. Draw with `rect`,
-- `circle`, `text`, `svg` and `button`, then call `show`. For the buttons, the block needs
-- `on = { mouse = kit.click }`.
function kit.canvas(self, frame, at)
  at = at or {}
  local x, y, columns, rows = space(frame, at)
  local size, name = cell(self), at.name or "canvas"
  local pages = self.cache.rexkit_pages or {}
  self.cache.rexkit_pages = pages
  pages[name] = pages[name] or { id = picture_id(self.id, "page", name) }
  local canvas = setmetatable({
    block = self, frame = frame, page = pages[name], x = x, y = y, columns = math.max(0, columns), rows = math.max(0, rows),
    parts = {}, buttons = {}, shapes = {},
  }, Canvas)
  canvas.width, canvas.height = canvas.columns * 8, canvas.rows * 8 * size.tall / size.wide
  if WINDOWS or not os.getenv("REXKIT_IMAGES") then canvas.show = function() return nil, NO_PICTURES end end
  if columns < 1 or rows < 1 then canvas.show = function() return nil, "there is no space" end end
  return canvas
end

-- Runs the button of a canvas that was clicked. Returns whether there was one.
function kit.click(self, event)
  if event.kind ~= "press" then return false end
  local newest = 0
  for _, page in pairs(self.cache.rexkit_pages or {}) do newest = math.max(newest, page.seen or 0) end
  for _, page in pairs(self.cache.rexkit_pages or {}) do
    local canvas = page.canvas
    -- Not one that the block no longer draws.
    if canvas and newest - page.seen < 0.5 then
      local x = (event.x - canvas.x + 0.5) * 8
      local y = (event.y - canvas.y + 0.5) * canvas.height / canvas.rows
      for i = #page.buttons, 1, -1 do
        local one = page.buttons[i]
        if x >= one.x and x < one.x + one.width and y >= one.y and y < one.y + one.height then
          one.run(self, x, y)
          return true
        end
      end
    end
  end
  return false
end

---------------------------------------------------------------------------------------------------
-- Ready-made parts: `ui` in `kit.block`, or `kit.show`

-- One set of colors for every block. `rexkit colors` changes them for all. `shade` goes on top of what is
-- behind the block, as much as `card`, `line` and `lit` say, so that Rex's own background shows.
local COLORS = {
  dark = {
    ink = "#ffffff", soft = "#a0a4ae", panel = "#262931", shade = "#ffffff", card = 0.06, line = 0.09, lit = 0.16, on_accent = "#ffffff",
    blue = "#3987e5", green = "#199e70", amber = "#c98500", violet = "#9085e9", red = "#e66767", danger = "#c23f3f",
  },
  light = {
    ink = "#16181d", soft = "#5b616e", panel = "#ffffff", shade = "#000000", card = 0.045, line = 0.08, lit = 0.13, on_accent = "#ffffff",
    blue = "#2a78d6", green = "#1baf7a", amber = "#eda100", violet = "#4a3aa7", red = "#e34948", danger = "#c23f3f",
  },
}
local SERIES = { "blue", "green", "amber", "violet", "red" }
local my_colors

-- Returns the colors: `ink` and `soft` for text, `panel` for what is on top of the rest, `accent`, `blue`, `green`, `amber`, `violet`, `red`, and `shade`
-- with the opacities `card`, `line` and `lit`.
function kit.colors()
  if my_colors then return my_colors end
  local file = io.open(ROOT .. "/rexkit/colors.json", "rb")
  local fine, mine = pcall(rex.json.decode, file and file:read("*a") or "{}")
  if file then file:close() end
  mine = fine and type(mine) == "table" and mine or {}
  my_colors = {}
  for key, value in pairs(COLORS[mine.base] or COLORS.dark) do my_colors[key] = value end
  for key, value in pairs(mine) do if type(value) == type(my_colors[key] or "") then my_colors[key] = value end end
  my_colors.accent = my_colors.accent or my_colors.blue
  return my_colors
end

kit.ui = {}
local PARTS = {}
local move_row -- defined with the mouse

local function ui_state(self)
  local state = self.cache.rexkit_ui
  if not state then
    state = { order = {}, rows = {}, areas = {}, moves = {}, scroll = 0, text = {}, edits = {}, read = {}, spots = {}, draws = 0 }
    self.cache.rexkit_ui = state
  end
  return state
end

-- The parts in a part. `condition and ui.text{...}` leaves one out.
local function inside(node)
  local list = {}
  for i = 1, table.maxn(node) do
    local one = node[i]
    if type(one) == "string" or type(one) == "number" then one = kit.ui.text{ one } end
    -- A dialog isn't between the others.
    if one and not (PARTS[one.is] or {}).floats then list[#list + 1] = { node = one, index = i } end
  end
  return list
end

-- Notes what a part has now, for a key that comes before the block draws again, and tells the block.
local function choose(self, node, i)
  node.selected = i
  if node.on_select then node.on_select(self, i, node.items[i]) end
  self:redraw()
end
local function flip(self, node)
  node.on = not node.on
  if node.on_change then node.on_change(self, node.on) end
  self:redraw()
end

-- Calls what the block gave a part, and shows what it changed.
local function tell(self, run, ...)
  if run then run(self, ...) end
  self:redraw()
end

-- A number without needless digits. Rex's `%g` writes them all.
local function short(value)
  local text = string.format(math.abs(value) >= 100 and "%.0f" or math.abs(value) >= 1 and "%.1f" or "%.3f", value)
  return text:find("%.") and text:gsub("0+$", ""):gsub("%.$", "") .. "" or text
end

local function color_of(ui, name, other)
  name = name or other
  return ui.colors[name] or name
end

local function shade(ui, x, y, width, height, much, radius)
  ui.page:rect(x, y, width, height, { fill = ui.colors.shade, opacity = much, radius = radius })
end

-- A number that goes to its new value in a few steps. Each step is a new picture, so it's over soon.
local function smooth(ui, id, value)
  if not value or os.getenv("REXKIT_SILENT") then return value end
  local all, now = ui.state.moves, rex.time.monotonic()
  local move = all[id]
  if not move then move = { from = value, to = value, at = 0 } all[id] = move end
  local part = math.min(1, (now - move.at) / 0.35)
  local shown = move.from + (move.to - move.from) * (1 - (1 - part) ^ 3)
  if move.to ~= value then move.from, move.to, move.at, part = shown, value, now, 0 end
  if part < 1 and not ui.state.moving then
    ui.state.moving = true
    ui.block:after(0.05, function(self) ui.state.moving = nil self:redraw() end)
  end
  return part < 1 and shown or value
end

local function height_of(ui, node, width)
  local pad = (node.pad or 0) * 2
  return node.height or PARTS[node.is].height(ui, node, width - pad) + pad
end

local function put(ui, node, path, x, y, width, height)
  local id = node.id or path
  local part = PARTS[node.is]
  ui.ids[node] = id
  if node.menu or part.focus and part.focus(node) then
    local order = ui.state.order
    order[#order + 1] = { id = id, node = node, top = y + ui.scroll, bottom = y + ui.scroll + height }
    if (ui.state.keyboard and ui.state.focus == id or ui.state.typing == id) then
      ui.page:rect(x - 2, y - 2, width + 4, height + 4, { radius = part.radius or 10, stroke = ui.colors.accent, stroke_width = 2 })
    end
  end
  local pad = node.pad or 0
  part.draw(ui, node, x + pad, y + pad, width - pad * 2, height - pad * 2, id)
  if node.menu or node.tip or node.drag ~= nil or node.on_drop or part == PARTS.menu or part == PARTS.select then
    local spots = ui.state.spots
    spots[#spots + 1] = { id = id, node = node, x = x, y = y, width = width, height = height }
  end
end

-- A place to click, which also moves the focus there.
local function press(ui, id, x, y, width, height, run)
  ui.page:button(x, y, width, height, function(self)
    ui.state.focus, ui.state.keyboard = id, false
    tell(self, run)
  end)
end

-- Which way a row goes: below each other when it's too narrow.
local function stacked(node, width) return node.stack and width < node.stack end

local function row_widths(ui, node, list, width)
  local gap, left, shares, widths = node.gap or 12, width, 0, {}
  left = left - gap * math.max(0, #list - 1)
  for i, one in ipairs(list) do
    local part = PARTS[one.node.is]
    widths[i] = one.node.width or not one.node.grow and not one.node.share and part.width and part.width(ui, one.node)
    if widths[i] then left = left - widths[i] else shares = shares + (one.node.share or 1) end
  end
  for i, one in ipairs(list) do
    widths[i] = widths[i] or math.max(0, left) * (one.node.share or 1) / shares
  end
  return widths
end

local function put_below(ui, node, x, y, width, height, id)
  local list, gap = inside(node), node.gap or 12
  local heights, growing, left = {}, 0, height - gap * math.max(0, #list - 1)
  for i, one in ipairs(list) do
    heights[i] = height_of(ui, one.node, width)
    left = left - heights[i]
    if one.node.grow then growing = growing + 1 end
  end
  for i, one in ipairs(list) do
    if one.node.grow and left > 0 then heights[i] = heights[i] + left / growing end
    put(ui, one.node, id .. "." .. one.index, x, y, width, heights[i])
    y = y + heights[i] + gap
  end
end

local function height_below(ui, node, width)
  local total, list = 0, inside(node)
  for _, one in ipairs(list) do total = total + height_of(ui, one.node, width) end
  return total + (node.gap or 12) * math.max(0, #list - 1)
end

-- What a part says as text. What can be done with its place goes along.
local function speak(ui, node, say)
  if not (node.menu or node.tip or node.drag ~= nil or node.on_drop) then return PARTS[node.is].say(ui, node, say) end
  PARTS[node.is].say(ui, node, function(what, run, owner, under)
    if type(what) == "table" then for _, one in ipairs(what) do one[4] = one[4] or node end end
    say(what, run, owner, under or node)
  end)
end

local function say_all(ui, node, say)
  for _, one in ipairs(inside(node)) do speak(ui, one.node, say) end
end

PARTS.column = { height = height_below, draw = put_below, say = say_all, fills = true }

-- What fits on one line stays on one.
local function say_row(ui, node, say)
  local lines, simple = {}, true
  for _, one in ipairs(inside(node)) do
    local mine = {}
    speak(ui, one.node, function(...) mine[#mine + 1] = { ... } end)
    simple = simple and (#mine == 0 or #mine == 1 and type(mine[1][1]) ~= "number")
    -- A row in this one is on the same line.
    if #mine == 1 and type(mine[1][1]) == "table" then mine = mine[1][1] end
    for _, line in ipairs(mine) do lines[#lines + 1] = line end
  end
  if simple and #lines > 0 then return say(lines) end
  for _, line in ipairs(lines) do say(unpack(line, 1, 4)) end
end

-- The parts of a row in lines, for when they don't fit beside each other.
local function row_lines(ui, node, list, width)
  local lines, line, used, gap = {}, {}, 0, node.gap or 12
  for _, one in ipairs(list) do
    local part = one.node
    local own = part.width or not part.grow and not part.share and PARTS[part.is].width and PARTS[part.is].width(ui, part)
    -- What takes the space that is left needs some of it, but empty space doesn't.
    local need = own or part.is == "space" and 0 or 60
    if #line > 0 and used + gap + need > width then
      lines[#lines + 1], line, used = line, {}, 0
    end
    used = used + (#line > 0 and gap or 0) + need
    line[#line + 1] = one
  end
  lines[#lines + 1] = line
  return lines
end

PARTS.row = {
  fills = true, say = say_row,
  height = function(ui, node, width)
    if stacked(node, width) then return height_below(ui, node, width) end
    local total = 0
    for number, line in ipairs(row_lines(ui, node, inside(node), width)) do
      local most = 0
      for i, wide in ipairs(row_widths(ui, node, line, width)) do most = math.max(most, height_of(ui, line[i].node, wide)) end
      total = total + most + (number > 1 and node.gap or number > 1 and 12 or 0)
    end
    return total
  end,
  draw = function(ui, node, x, y, width, height, id)
    if stacked(node, width) then return put_below(ui, node, x, y, width, height, id) end
    local lines, left = row_lines(ui, node, inside(node), width), x
    for _, line in ipairs(lines) do
      local widths, most = row_widths(ui, node, line, width), 0
      for i, wide in ipairs(widths) do most = math.max(most, height_of(ui, line[i].node, wide)) end
      if #lines == 1 then most = height end
      x = left
      for i, wide in ipairs(widths) do
        local one = line[i].node
        local tall = PARTS[one.is].fills and most or height_of(ui, one, wide)
        put(ui, one, id .. "." .. line[i].index, x, y + (most - tall) / 2, wide, tall)
        x = x + wide + (node.gap or 12)
      end
      y = y + most + (node.gap or 12)
    end
  end,
}

local function grid_of(ui, node, width)
  local list, gap = inside(node), node.gap or 12
  local across = math.max(1, math.min(#list, node.columns or 99, math.floor((width + gap) / ((node.min or 170) + gap))))
  -- Not three and then one.
  if #list % across ~= 0 and #list % 2 == 0 and across % 2 == 1 and across > 1 then across = across - 1 end
  local wide, tall = (width - gap * (across - 1)) / across, 0
  for _, one in ipairs(list) do tall = math.max(tall, height_of(ui, one.node, wide)) end
  return list, gap, across, wide, tall
end
PARTS.grid = {
  fills = true, say = say_all,
  height = function(ui, node, width)
    local list, gap, across, _, tall = grid_of(ui, node, width)
    local rows = math.ceil(#list / across)
    return rows * tall + math.max(0, rows - 1) * gap
  end,
  draw = function(ui, node, x, y, width, _, id)
    local list, gap, across, wide, tall = grid_of(ui, node, width)
    for i, one in ipairs(list) do
      put(ui, one.node, id .. "." .. one.index, x + (i - 1) % across * (wide + gap), y + math.floor((i - 1) / across) * (tall + gap), wide, tall)
    end
  end,
}

local function card_top(node) return node.title and 30 or 0 end
PARTS.card = {
  fills = true, radius = 16, focus = function(node) return node.on_press end,
  height = function(ui, node, width) return height_below(ui, node, width - 32) + card_top(node) + 32 end,
  draw = function(ui, node, x, y, width, height, id)
    shade(ui, x, y, width, height, ui.colors.card, 14)
    if node.selected then ui.page:rect(x, y, width, height, { radius = 14, stroke = color_of(ui, node.color, "accent"), stroke_width = 1.5 }) end
    if node.on_press then press(ui, id, x, y, width, height, node.on_press) end
    if node.title then
      local note = node.note and ui.page:measure(node.note, { size = 12 }) + 12 or 0
      ui.page:text(x + 16, y + 27, node.title, { size = 14, weight = 600, fill = ui.colors.ink, width = width - 32 - note })
      if node.note then ui.page:text(x + width - 16, y + 27, node.note, { size = 12, fill = ui.colors.soft, align = "right" }) end
    end
    local top = card_top(node)
    put_below(ui, node, x + 16, y + 16 + top, width - 32, height - 32 - top, id)
  end,
  say = function(ui, node, say)
    if node.title then say(node.title .. (node.note and " (" .. node.note .. ")" or ""), node.on_press, node) end
    say(1)
    say_all(ui, node, say)
    say(-1)
  end,
  key = function(self, node, key) if key == "enter" or key == "space" then tell(self, node.on_press) return true end end,
}

local function letters(node, size) return { size = node.size or size, weight = node.weight, italic = node.italic, font = node.font } end
-- The lines of a text that is wrapped at words.
local function wrapped(ui, node, width)
  local o, lines = letters(node, 14), {}
  for whole in (tostring(node[1] or "") .. "\n"):gmatch("(.-)\n") do
    local line = ""
    for word in whole:gmatch("%S+") do
      local longer = line == "" and word or line .. " " .. word
      if line ~= "" and ui.page:measure(longer, o) > width then
        lines[#lines + 1], line = line, word
      else
        line = longer
      end
    end
    lines[#lines + 1] = line
  end
  return lines
end
PARTS.text = {
  width = function(ui, node) return not node.wrap and not node.align and ui.page:measure(node[1] or "", letters(node, 14)) + 1 end,
  height = function(ui, node, width) return (node.wrap and #wrapped(ui, node, width) or 1) * math.floor((node.size or 14) * 1.4 + 0.5) end,
  draw = function(ui, node, x, y, width)
    local size, o = node.size or 14, letters(node, 14)
    local lines = node.wrap and wrapped(ui, node, width) or { tostring(node[1] or "") }
    o.fill, o.align, o.width = color_of(ui, node.color, "ink"), node.align, width + 1
    x = x + (node.align == "center" and width / 2 or node.align == "right" and width or 0)
    for i, line in ipairs(lines) do ui.page:text(x, y + (i - 1) * math.floor(size * 1.4 + 0.5) + size * 1.05, line, o) end
  end,
  say = function(_, node, say) say(tostring(node[1] or "")) end,
}

PARTS.space = {
  height = function() return 0 end, draw = function() end, say = function() end,
}
PARTS.line = {
  height = function() return 1 end, say = function() end,
  draw = function(ui, _, x, y, width) shade(ui, x, y, width, 1, ui.colors.line) end,
}

PARTS.badge = {
  width = function(ui, node) return ui.page:measure(node[1], { size = 11, weight = 600 }) + 18 end,
  height = function() return 22 end,
  draw = function(ui, node, x, y, _, height)
    local color, width = color_of(ui, node.color, "soft"), ui.page:measure(node[1], { size = 11, weight = 600 }) + 18
    ui.page:rect(x, y + (height - 22) / 2, width, 22, { fill = color, opacity = 0.22, radius = 11 })
    ui.page:text(x + width / 2, y + height / 2 + 4, node[1], { size = 11, weight = 600, fill = ui.colors.ink, align = "center" })
  end,
  say = function(_, node, say) say("(" .. node[1] .. ")") end,
}

PARTS.button = {
  radius = 18, focus = function(node) return not node.off end,
  width = function(ui, node) return ui.page:measure(node[1], { size = 13, weight = 600 }) + 32 end,
  height = function() return 32 end,
  draw = function(ui, node, x, y, width, height, id)
    local fill = node.kind == "primary" and ui.colors.accent or node.kind == "danger" and ui.colors.danger
    if fill then ui.page:rect(x, y, width, height, { fill = fill, radius = height / 2, opacity = node.off and 0.4 or nil })
    else shade(ui, x, y, width, height, node.off and ui.colors.card or ui.colors.lit, height / 2) end
    ui.page:text(x + width / 2, y + height / 2 + 4.5, node[1],
      { size = 13, weight = 600, fill = node.off and ui.colors.soft or fill and ui.colors.on_accent or ui.colors.ink, align = "center" })
    if not node.off then press(ui, id, x, y, width, height, node.on_press) end
  end,
  say = function(_, node, say) say(node.off and "(" .. node[1] .. ")" or "[ " .. node[1] .. " ]", not node.off and node.on_press, node) end,
  key = function(self, node, key) if key == "enter" or key == "space" then tell(self, node.on_press) return true end end,
}

PARTS.switch = {
  radius = 14, focus = function() return true end,
  height = function() return 26 end,
  draw = function(ui, node, x, y, width, height, id)
    ui.page:text(x, y + 18, node[1] or "", { size = 14, fill = ui.colors.ink, width = width - 56 })
    local left = x + width - 42
    if node.on then ui.page:rect(left, y + 1, 42, 24, { fill = ui.colors.accent, radius = 12 }) else shade(ui, left, y + 1, 42, 24, ui.colors.lit, 12) end
    ui.page:circle(left + (node.on and 30 or 12), y + 13, 9, { fill = "#ffffff" })
    press(ui, id, x, y, width, height, function(self) flip(self, node) end)
  end,
  say = function(_, node, say)
    say((node.on and "[x] " or "[ ] ") .. (node[1] or ""), function(self) flip(self, node) end, node)
  end,
  key = function(self, node, key) if key == "enter" or key == "space" then flip(self, node) return true end end,
}

PARTS.tabs = {
  radius = 17, focus = function() return true end,
  width = function(ui, node)
    local width = 0
    for _, one in ipairs(node.items) do width = width + ui.page:measure(one, { size = 12, weight = 600 }) + 24 end
    return width + 4
  end,
  height = function() return 28 end,
  draw = function(ui, node, x, y, width, height, id)
    local each = {}
    width = math.min(width, PARTS.tabs.width(ui, node))
    shade(ui, x, y, width, height, ui.colors.card, height / 2)
    local at = x + 2
    for i, one in ipairs(node.items) do
      each[i] = ui.page:measure(one, { size = 12, weight = 600 }) + 24
      local on = (node.selected or 1) == i
      if on then shade(ui, at, y + 2, each[i], height - 4, ui.colors.lit, height / 2 - 2) end
      ui.page:text(at + each[i] / 2, y + height / 2 + 4, one, { size = 12, weight = 600, fill = on and ui.colors.ink or ui.colors.soft, align = "center" })
      press(ui, id, at, y - 3, each[i], height + 6, function(self) choose(self, node, i) end)
      at = at + each[i]
    end
  end,
  say = function(_, node, say)
    local names = {}
    for i, one in ipairs(node.items) do names[i] = (node.selected or 1) == i and "<" .. one .. ">" or one end
    say(table.concat(names, " | "), function(self)
      choose(self, node, (node.selected or 1) % #node.items + 1)
    end, node)
  end,
  key = function(self, node, key)
    local by = ({ left = -1, right = 1 })[key]
    if not by then return end
    local to = (node.selected or 1) + by
    if node.items[to] then choose(self, node, to) end
    return true
  end,
}

-- Rex's own line for typing, so that every keyboard works, a phone's too, and keys of the block don't get in the way.
local function ask(self, node)
  local text = self:input{ title = (node.title or node.placeholder or "Text") .. ": ", text = tostring(node.value or "") }
  if text then tell(self, node.on_change, text) end
end
PARTS.input = {
  focus = function() return true end,
  height = function(_, node) return node.title and 56 or 34 end,
  draw = function(ui, node, x, y, width, height, id)
    if node.title then ui.page:text(x, y + 13, node.title, { size = 12, weight = 600, fill = ui.colors.soft, width = width }) end
    local top, value = y + height - 34, tostring(node.value or "")
    shade(ui, x, top, width, 34, ui.colors.card, 8)
    ui.page:rect(x + 0.5, top + 0.5, width - 1, 33, { radius = 8, stroke = ui.colors.shade, stroke_width = 1, opacity = ui.colors.lit })
    ui.page:text(x + 12, top + 22, value ~= "" and value or node.placeholder or "", { size = 14, fill = value ~= "" and ui.colors.ink or ui.colors.soft, width = width - 24 })
    press(ui, id, x, y, width, height, function(self) ask(self, node) end)
  end,
  say = function(_, node, say)
    say((node.title or node.placeholder or "Text") .. ": " .. tostring(node.value or "") .. "_", function(self) ask(self, node) end, node)
  end,
  key = function(self, node, key) if key == "enter" or key == "space" then ask(self, node) return true end end,
}

local function say_part(value) return string.format("%.0f%%", (value or 0) * 100) end
-- How a value from 0 to 1 is written. `label` says it in another way.
local function label_of(node) return node.label or node.value and say_part(node.value) or "–" end

PARTS.ring = {
  focus = function() return false end,
  height = function() return 48 end,
  draw = function(ui, node, x, y, width, height, id)
    local color, middle = color_of(ui, node.color, "accent"), y + height / 2
    local value = node.smooth and smooth(ui, id, node.value) or node.value or 0
    local around = 2 * math.pi * 20
    ui.page:svg(string.format('<circle cx="%.1f" cy="%.1f" r="20" fill="none" stroke="%s" stroke-opacity="0.22" stroke-width="7"/>', x + 24, middle, color))
    if value > 0 then
      ui.page:svg(string.format('<circle cx="%.1f" cy="%.1f" r="20" fill="none" stroke="%s" stroke-width="7" stroke-linecap="round" '
        .. 'stroke-dasharray="%.1f %.1f" transform="rotate(-90 %.1f %.1f)"/>', x + 24, middle, color, around * math.min(value, 0.999), around * 2, x + 24, middle))
    end
    ui.page:text(x + 58, middle - 13, node[1] or "", { size = 12, weight = 600, fill = ui.colors.soft, width = width - 58 })
    ui.page:text(x + 58, middle + 9, label_of(node), { size = 21, weight = 700, fill = ui.colors.ink, width = width - 58 })
    ui.page:text(x + 58, middle + 25, node.note or "", { size = 11, fill = ui.colors.soft, width = width - 58 })
  end,
  say = function(_, node, say) say((node[1] or "") .. ": " .. label_of(node) .. (node.note and " (" .. node.note .. ")" or "")) end,
}

PARTS.bar = {
  height = function(_, node) return (node[1] or node.label) and 26 or 6 end,
  draw = function(ui, node, x, y, width, height, id)
    if node[1] or node.label then
      ui.page:text(x, y + 13, node[1] or "", { size = 13, weight = 500, fill = ui.colors.ink, width = width - 70 })
      ui.page:text(x + width, y + 13, label_of(node), { size = 12, fill = ui.colors.soft, align = "right" })
    end
    local value = math.max(0, math.min(1, node.smooth and smooth(ui, id, node.value) or node.value or 0))
    shade(ui, x, y + height - 6, width, 6, ui.colors.line, 3)
    if value > 0 then ui.page:rect(x, y + height - 6, math.max(6, width * value), 6, { fill = color_of(ui, node.color, "accent"), radius = 3 }) end
  end,
  say = function(_, node, say)
    local full = math.floor(math.max(0, math.min(1, node.value or 0)) * 10 + 0.5)
    say((node[1] and node[1] .. ": " or "") .. string.rep("#", full) .. string.rep("-", 10 - full) .. " " .. label_of(node))
  end,
}

PARTS.stat = {
  height = function(_, node) return node.note and 62 or 46 end,
  draw = function(ui, node, x, y, width)
    ui.page:text(x, y + 12, node[1] or "", { size = 12, weight = 600, fill = ui.colors.soft, width = width })
    ui.page:text(x, y + 41, tostring(node.value or "–"), { size = 28, weight = 700, fill = ui.colors.ink, width = width })
    if node.note then ui.page:text(x, y + 59, node.note, { size = 12, fill = color_of(ui, node.color, "soft"), width = width }) end
  end,
  say = function(_, node, say) say((node[1] or "") .. ": " .. tostring(node.value or "–") .. (node.note and " (" .. node.note .. ")" or "")) end,
}

-- The lines of a chart: `values` for one, or `series`.
local function series_of(ui, node)
  local list, top, bottom = {}, node.max, node.min or 0
  for i, one in ipairs(node.series or { { values = node.values or {}, color = node.color } }) do
    list[i] = { values = one.values or {}, name = one.name, label = one.label, color = color_of(ui, one.color, SERIES[(i - 1) % #SERIES + 1]) }
  end
  if not top then
    top = 0
    for _, one in ipairs(list) do for _, value in ipairs(one.values) do top = math.max(top, value) end end
    -- To a round number, so that it doesn't change all the time.
    local step = 10 ^ math.floor(math.log10(math.max(top, 1e-9)))
    for _, by in ipairs{ 1, 2, 5, 10 } do if top <= by * step then top = by * step break end end
  end
  return list, math.max(top, bottom + 1e-9), bottom
end
PARTS.chart = {
  fills = true,
  height = function(_, node) return node.grow and 90 or 130 end,
  draw = function(ui, node, x, y, width, height)
    local list, top, bottom = series_of(ui, node)
    local write = node.format or short
    local page, c, right = ui.page, ui.colors, x + width
    if list[1] and list[1].name then
      local at = x
      for _, one in ipairs(list) do
        page:circle(at + 4, y + 7, 4, { fill = one.color })
        local text = one.name .. (one.label and " " .. one.label or "")
        page:text(at + 13, y + 11, text, { size = 11, fill = c.soft })
        at = at + 13 + page:measure(text, { size = 11 }) + 14
      end
      y, height = y + 24, height - 24
    end
    local below = node.labels and 18 or 4
    local tall, room = height - below - 6, 0
    y = y + 6
    for _, value in ipairs{ top, (top + bottom) / 2 } do room = math.max(room, page:measure(write(value), { size = 10 }) + 10) end
    local wide = width - room
    for i, value in ipairs{ top, (top + bottom) / 2, bottom } do
      local at = y + (i - 1) * tall / 2
      shade(ui, x, at, wide, 1, c.line)
      if i < 3 then page:text(right, at + 4, write(value), { size = 10, fill = c.soft, align = "right" }) end
    end
    for i, text in ipairs(node.labels or {}) do
      local count = #node.labels
      local align = i == 1 and "left" or i == count and "right" or "center"
      page:text(x + (count > 1 and (i - 1) * wide / (count - 1) or 0), y + tall + 16, text, { size = 10, fill = c.soft, align = align })
    end
    local function up(value) return y + tall - math.max(0, math.min(1, (value - bottom) / (top - bottom))) * tall end
    for number, one in ipairs(list) do
      local values = one.values
      if node.kind == "bars" then
        local slot = wide / math.max(1, node.count or #values)
        local each = math.max(1, math.min(24, slot / #list - 2))
        for i, value in ipairs(values) do
          local at, left = up(value), x + (i - 0.5) * slot + (number - 1 - #list / 2) * (each + 2) + 1
          local round = math.min(4, each / 2, y + tall - at)
          if value > bottom then
            page:svg(string.format('<path d="M%.1f %.1fv%.1fq0 -%.1f %.1f -%.1fh%.1fq%.1f 0 %.1f %.1fv%.1fz" fill="%s"/>', left, y + tall,
              -(y + tall - at - round), round, round, round, each - round * 2, round, round, round, y + tall - at - round, one.color))
          end
        end
      elseif #values > 1 then
        local count, path = math.max(node.count or #values, #values), {}
        local function across(i) return x + wide - (#values - i) * wide / (count - 1) end
        path[1] = string.format("M%.1f %.1f", across(1), up(values[1]))
        -- Round, but never above or below what was measured.
        local slope, step = {}, wide / (count - 1)
        for i = 1, #values do
          local before = i > 1 and up(values[i]) - up(values[i - 1]) or nil
          local after = i < #values and up(values[i + 1]) - up(values[i]) or nil
          local a, b = before or after, after or before
          slope[i] = a * b > 0 and 2 * a * b / (a + b) or 0
        end
        for i = 2, #values do
          path[i] = string.format("C%.1f %.1f %.1f %.1f %.1f %.1f", across(i - 1) + step / 3, up(values[i - 1]) + slope[i - 1] / 3,
            across(i) - step / 3, up(values[i]) - slope[i] / 3, across(i), up(values[i]))
        end
        local line = table.concat(path)
        ui.count = ui.count + 1
        page:svg(string.format('<defs><linearGradient id="fade%d" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s" stop-opacity="0.4"/>'
          .. '<stop offset="1" stop-color="%s" stop-opacity="0.02"/></linearGradient></defs><path d="%sL%.1f %.1fL%.1f %.1fZ" fill="url(#fade%d)"/>'
          .. '<path d="%s" fill="none" stroke="%s" stroke-width="2" stroke-linejoin="round"/>', ui.count, one.color, one.color, line,
          across(#values), y + tall, across(1), y + tall, ui.count, line, one.color))
        page:circle(across(#values), up(values[#values]), 4, { fill = one.color })
      end
    end
  end,
  say = function(ui, node, say)
    local write = node.format or short
    for _, one in ipairs((series_of(ui, node))) do
      local low, high = math.huge, -math.huge
      for _, value in ipairs(one.values) do low, high = math.min(low, value), math.max(high, value) end
      if #one.values > 0 then
        say(string.format("%s: now %s, lowest %s, highest %s", one.name or node.name or "Chart", write(one.values[#one.values]), write(low), write(high)))
      end
    end
  end,
}

-- A list, and a table, which is a list with cells.
local function row_of(node, item)
  local row = node.row and node.row(item) or item
  return type(row) == "table" and row or { text = tostring(row) }
end
local function row_height(node)
  if node.row_height then return node.row_height end
  if node.is == "table" then return 28 end
  local first = node.items[1] and row_of(node, node.items[1]) or {}
  return first.note and 46 or first.bar and 38 or 32
end
local function head_height(node) return node.header and 28 or 0 end
-- The first row to show, so that the selected one is in view.
local function first_row(ui, node, id, shown)
  local at, most = ui.state.rows[id] or { first = 1 }, math.max(1, #node.items - shown + 1)
  if node.selected and node.selected ~= at.selected then
    if node.selected < at.first then at.first = node.selected
    elseif node.selected >= at.first + shown then at.first = node.selected - shown + 1 end
  end
  at.selected, at.shown, at.first = node.selected, shown, math.max(1, math.min(at.first, most))
  ui.state.rows[id] = at
  return at.first
end
local function cell_widths(ui, node, width)
  local widths, left, open, count = {}, width - 20, 0, 0
  for _, item in ipairs(node.items) do count = math.max(count, #(row_of(node, item).cells or row_of(node, item))) end
  count = math.max(count, #(node.header or {}))
  for i = 1, count do
    local column = (node.columns or {})[i] or {}
    widths[i] = column.width
    if not widths[i] and i > 1 then -- as wide as what is in it
      widths[i] = ui.page:measure((node.header or {})[i] or "", { size = 11, weight = 600 })
      for n = 1, math.min(#node.items, 40) do
        local cells = row_of(node, node.items[n])
        widths[i] = math.max(widths[i], ui.page:measure((cells.cells or cells)[i] or "", { size = 13 }))
      end
      widths[i] = widths[i] + 16
    end
    if widths[i] then left = left - widths[i] else open = open + 1 end
  end
  for i = 1, count do widths[i] = widths[i] or math.max(40, left / open) end
  return widths
end

local LIST = {
  fills = true, radius = 12, list = true,
  focus = function(node) return node.on_select or node.on_open or node.on_move end,
  height = function(_, node)
    return (node.grow and math.min(#node.items, 3) or #node.items == 0 and 1 or #node.items) * row_height(node) + head_height(node)
  end,
  draw = function(ui, node, x, y, width, height, id)
    local page, c, tall, head = ui.page, ui.colors, row_height(node), head_height(node)
    local shown = math.max(1, math.floor((height - head + 1) / tall))
    local first, widths = first_row(ui, node, id, shown), node.is == "table" and cell_widths(ui, node, width)
    local areas = ui.state.areas
    areas[#areas + 1] = { x = x, y = y, width = width, height = height, id = id, count = #node.items, node = node, head = head, tall = tall }
    local function cells(list, top, o)
      local at = x + 10
      for i, wide in ipairs(widths) do
        local align = ((node.columns or {})[i] or {}).align
        page:text(align == "right" and at + wide - 4 or at, top, list[i] == nil and "" or list[i],
          { size = o.size, weight = o.weight, fill = i == 1 and o.fill or c.soft, align = align, width = wide - 8 })
        at = at + wide
      end
    end
    if node.header then
      cells(node.header, y + 17, { size = 11, weight = 600, fill = c.soft })
      shade(ui, x, y + head - 2, width, 1, c.line)
    end
    if #node.items == 0 then page:text(x + 10, y + head + 20, node.empty or "Nothing here", { size = 13, fill = c.soft }) end
    local more = #node.items > shown
    local wide = width - (more and 8 or 0)
    for i = first, math.min(#node.items, first + shown - 1) do
      local item, top = node.items[i], y + head + (i - first) * tall
      local row = row_of(node, item)
      if node.selected == i then shade(ui, x, top + 1, wide, tall - 2, c.lit, 8) end
      if widths then
        cells(row.cells or row, top + 19, { size = 13, fill = color_of(ui, row.color, "ink") })
      else
        local left, right = x + 10, x + wide - 10
        if row.icon then
          page:svg(string.format('<image x="%.1f" y="%.1f" width="28" height="28" xlink:href="data:image/png;base64,%s"/>', left - 4, top + (tall - 28) / 2, row.icon))
          left = left + 34
        elseif row.letter then
          shade(ui, left - 1, top + (tall - 22) / 2, 22, 22, c.line, 6)
          page:text(left + 10, top + tall / 2 + 4, row.letter, { size = 11, weight = 700, fill = c.soft, align = "center" })
          left = left + 34
        elseif row.dot then
          page:circle(left + 4, top + (row.note and 17 or tall / 2), 4, { fill = color_of(ui, row.dot) })
          left = left + 18
        end
        local line = row.note and top + 19 or row.bar and top + 17 or top + tall / 2 + 5
        if row.value then
          page:text(right, line, row.value, { size = 12, fill = c.soft, align = "right" })
          right = right - page:measure(row.value, { size = 12 }) - 10
        end
        page:text(left, line, row.text or "", { size = 13, weight = 500, fill = color_of(ui, row.color, "ink"), width = right - left })
        if row.note then page:text(left, line + 17, row.note, { size = 12, fill = c.soft, width = x + wide - 10 - left }) end
        if row.bar then
          local length = x + wide - 10 - left
          shade(ui, left, top + tall - 12, length, 4, c.line, 2)
          page:rect(left, top + tall - 12, math.max(4, length * math.max(0, math.min(1, row.bar))), 4, { fill = color_of(ui, node.color, "accent"), radius = 2 })
        end
      end
      if node.on_select or node.on_open then
        press(ui, id, x, top, wide, tall, function(self)
          if node.on_select and node.selected ~= i then choose(self, node, i)
          elseif node.on_open then node.on_open(self, i, item) end
        end)
      end
    end
    if more then
      local room = height - head
      shade(ui, x + width - 4, y + head + room * (first - 1) / #node.items, 4, room * shown / #node.items, c.lit, 2)
    end
  end,
  say = function(ui, node, say)
    if node.header then say(table.concat(node.header, " | ")) end
    if #node.items == 0 then say(node.empty or "Nothing here") end
    for i, item in ipairs(node.items) do
      local row, text = row_of(node, item), nil
      if node.is == "table" then
        text = {}
        for n, one in ipairs(row.cells or row) do text[n] = tostring(one) end
        text = table.concat(text, " | ")
      else
        text = (row.text or "") .. (row.value and "  " .. row.value or "") .. (row.note and " (" .. row.note .. ")" or "")
      end
      say((node.selected == i and "> " or "- ") .. text, (node.on_select or node.on_open) and function(self)
        if node.on_select and node.selected ~= i then choose(self, node, i) elseif node.on_open then node.on_open(self, i, item) end
      end, nil, (node.on_move or node.menu) and { list = node, index = i, id = ui.ids[node] } or nil)
    end
  end,
  key = function(self, node, key, state, id)
    local at = state.rows[id] or { shown = 1 }
    local by = ({ up = -1, down = 1, pageup = -at.shown, pagedown = at.shown, home = -#node.items, ["end"] = #node.items })[key]
    if by and node.on_select and #node.items > 0 then
      local to = math.max(1, math.min(#node.items, (node.selected or (by > 0 and 0 or 2)) + by))
      if to ~= node.selected then choose(self, node, to) end
      return true
    elseif (key == "alt+up" or key == "alt+down") and node.on_move and node.selected then
      move_row(self, node, node.selected, node.selected + (key == "alt+up" and -1 or 1))
      return true
    elseif (key == "enter" or key == "space") and node.on_open and node.items[node.selected or 0] then
      tell(self, node.on_open, node.selected, node.items[node.selected])
      return true
    end
  end,
}
PARTS.list, PARTS.table = LIST, LIST

---------------------------------------------------------------------------------------------------
-- Parts that open, are typed in, or are dragged

-- Moves to `id`, and gives it all keys from now on.
local function start_typing(state, id) state.focus, state.typing = id, id end
-- The part that gets the keys as they are typed, if it's still there.
local function typing_in(state)
  if not state.typing then return end
  for _, one in ipairs(state.order) do if one.id == state.typing and PARTS[one.node.is].type then return one end end
  state.typing = nil
end

-- One entry of a menu: a text, "-" for a line, or a table.
local function entry_of(node, item)
  if item == "-" then return { line = true } end
  if node.is == "select" then return row_of(node, item) end
  if type(item) ~= "table" then return { text = tostring(item) } end
  return item.text and item or setmetatable({ text = item[1] or "" }, { __index = item })
end
-- What is open now: the `menu` of any part, or the items of a menu or a select.
local function open_items(pop, node) return pop.context and node.menu or node.items or {} end
local function open(state, id, node, at)
  state.pop = { id = id, at = node.is == "select" and not at and node.selected or nil, first = 1, context = at and true, x = at and at.x, y = at and at.y }
end
local function toggle(self, id, node)
  local state = self.cache.rexkit_ui
  if state.pop and state.pop.id == id then state.pop = nil else open(state, id, node) end
  self:redraw()
end
-- Does what an entry says, once.
local function pick(self, node, i)
  local state = self.cache.rexkit_ui
  local pop = state.pop
  local item = pop and open_items(pop, node)[i]
  local entry = item and entry_of(pop.context and {} or node, item)
  if not entry or entry.line or entry.off then return end
  state.pop = nil
  if node.is == "select" and not pop.context then return choose(self, node, i) end
  if entry.on_press then entry.on_press(self) end
  local run = pop.context and node.on_menu or not pop.context and node.on_select
  tell(self, run, i, item)
end

local function opener_part(ui, node, x, y, width, height, id, text, soft)
  shade(ui, x, y, width, height, ui.colors.lit, 8)
  ui.page:text(x + 12, y + height / 2 + 4.5, text, { size = 13, weight = 500, fill = soft and ui.colors.soft or ui.colors.ink, width = width - 36 })
  local right, middle = x + width - 20, y + height / 2
  ui.page:svg(string.format('<path d="M %.1f %.1f l 4 4 l 4 -4" fill="none" stroke="%s" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>',
    right, middle - 2, ui.colors.soft))
  press(ui, id, x, y, width, height, function(self) toggle(self, id, node) end)
end
local function open_with_keys(self, node, key, _, id)
  if key == "enter" or key == "space" or key == "down" then toggle(self, id, node) return true end
end

PARTS.menu = {
  radius = 10, focus = function(node) return not node.off end,
  width = function(ui, node) return ui.page:measure(node[1] or "More", { size = 13, weight = 500 }) + 44 end,
  height = function() return 32 end,
  draw = function(ui, node, x, y, width, height, id) opener_part(ui, node, x, y, width, height, id, node[1] or "More") end,
  say = function(ui, node, say) say("[ " .. (node[1] or "More") .. " v ]", function(self) toggle(self, ui.ids[node], node) end, node) end,
  key = open_with_keys,
}

local function chosen(node)
  local item = node.items[node.selected or 0]
  return item ~= nil and (row_of(node, item).text or "") or nil
end
PARTS.select = {
  radius = 10, focus = function() return true end,
  height = function(_, node) return node.title and 54 or 32 end,
  draw = function(ui, node, x, y, width, height, id)
    if node.title then ui.page:text(x, y + 13, node.title, { size = 12, weight = 600, fill = ui.colors.soft, width = width }) end
    local text = chosen(node)
    opener_part(ui, node, x, y + height - 32, width, 32, id, text or node.placeholder or "Choose", not text)
  end,
  say = function(ui, node, say)
    say((node.title and node.title .. ": " or "") .. "[ " .. (chosen(node) or node.placeholder or "Choose") .. " v ]",
      function(self) toggle(self, ui.ids[node], node) end, node)
  end,
  key = open_with_keys,
}

-- A value on its steps, and between the ends.
local function slide(self, node, value, done)
  local low, high = node.min or 0, node.max or 1
  local step = node.step or (high - low) / 100
  value = low + math.floor((value - low) / step + 0.5) * step
  value = tonumber(string.format("%.10g", math.max(low, math.min(high, value))))
  if value ~= node.value then
    node.value = value
    if node.on_change then node.on_change(self, value) end
  end
  if done and node.on_done then node.on_done(self, value) end
  self:redraw()
end
local function slid(node)
  if node.label then return node.label end
  return node.value and short(node.value) .. (node.unit and " " .. node.unit or "") or "–"
end
PARTS.slider = {
  radius = 10, focus = function() return true end,
  height = function(_, node) return node[1] and 42 or 22 end,
  draw = function(ui, node, x, y, width, height, id)
    if node[1] then
      ui.page:text(x, y + 13, node[1], { size = 13, weight = 500, fill = ui.colors.ink, width = width - 90 })
      ui.page:text(x + width, y + 13, slid(node), { size = 12, fill = ui.colors.soft, align = "right" })
    end
    local low, high, middle = node.min or 0, node.max or 1, y + height - 11
    local part = math.max(0, math.min(1, ((node.value or low) - low) / math.max(1e-9, high - low)))
    local left, long = x + 9, math.max(1, width - 18)
    shade(ui, x, middle - 3, width, 6, ui.colors.lit, 3)
    ui.page:rect(x, middle - 3, 9 + long * part, 6, { fill = color_of(ui, node.color, "accent"), radius = 3 })
    ui.page:circle(left + long * part, middle, 9, { fill = "#ffffff", stroke = "#000000", stroke_width = 0.5 })
    ui.page:button(x, y, width, height, function(self, at)
      ui.state.focus, ui.state.keyboard = id, false
      slide(self, node, low + (at - left) / long * (high - low))
    end)
    local mine = ui.page.buttons[#ui.page.buttons]
    mine.id, mine.hold = id, function(self, at, _, done) slide(self, node, low + (at - left) / long * (high - low), done) end
  end,
  say = function(_, node, say)
    local low, high = node.min or 0, node.max or 1
    local full = math.floor(math.max(0, math.min(1, ((node.value or low) - low) / math.max(1e-9, high - low))) * 10 + 0.5)
    say((node[1] and node[1] .. ": " or "") .. string.rep("=", full) .. "o" .. string.rep("-", 10 - full) .. " " .. slid(node), nil, node)
  end,
  key = function(self, node, key)
    local low, high = node.min or 0, node.max or 1
    local step, value = node.step or (high - low) / 100, node.value or low
    local to = ({ left = value - step, right = value + step, down = value - step, up = value + step,
      pagedown = value - step * 10, pageup = value + step * 10, home = low, ["end"] = high })[key]
    if to then slide(self, node, to, true) return true end
  end,
}

---------------------------------------------------------------------------------------------------
-- Cells of text on a picture, for what has to keep up with typing: a new picture for each letter is too slow.

-- The cells that are wholly in a place on the page: the first column and row, from 0, and how many.
local function cells_in(ui, x, y, width, height)
  local tall = ui.page.height / math.max(1, ui.page.rows)
  local left, top = math.ceil(x / 8 - 0.01), math.ceil(y / tall - 0.01)
  return left, top, math.max(0, math.floor((x + width) / 8 + 0.01) - left), math.max(0, math.floor((y + height) / tall + 0.01) - top)
end
local function row_points(ui) return ui.page.height / math.max(1, ui.page.rows) end

-- The letters of a text, without splitting any. A mark that goes on top of a letter stays with it.
local function letters_in(text)
  local list = {}
  for one in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    if #list > 0 and #one > 1 and rex.text.width(one) == 0 then list[#list] = list[#list] .. one else list[#list + 1] = one end
  end
  return list
end
local widths_of = {}
local function width_of(letter)
  if #letter == 1 then return letter == "\t" and 2 or 1 end
  widths_of[letter] = widths_of[letter] or rex.text.width(letter)
  return widths_of[letter]
end

local styles_made = {}
local function style_of(key, options)
  if not styles_made[key] then styles_made[key] = rex.tui.style(options) end
  return styles_made[key]
end
-- Letters with their styles, { letter, style }, as spans for `frame:print` that fill `columns`. The one at `cursor`,
-- a column from 0, is inverted.
local function spans(row, columns, cursor)
  local list, text, style, used = {}, "", nil, 0
  local function add(letter, how)
    if how ~= style and text ~= "" then list[#list + 1], text = style and style(text) or text, "" end
    text, style = text .. letter, how
  end
  local inverted = style_of("cursor", { reverse = true })
  for _, one in ipairs(row) do
    local wide = width_of(one[1])
    if used + wide > columns then break end
    add(one[1] == "\t" and "  " or one[1], used == cursor and inverted or one[2])
    used = used + wide
  end
  while used < columns do
    add(" ", used == cursor and inverted or nil)
    used = used + 1
  end
  list[#list + 1] = style and style(text) or text
  return list
end

---------------------------------------------------------------------------------------------------
-- Several lines to type

do
-- The lines of a text at a width, as the first and last letter of each.
local function lines_of(list, columns)
  local lines, from, used, space = {}, 1, 0, nil
  for i, letter in ipairs(list) do
    if letter == "\n" then
      lines[#lines + 1] = { from = from, to = i - 1 }
      from, used, space = i + 1, 0, nil
    else
      local wide = width_of(letter)
      if used + wide > columns and i > from then
        local cut = space or i - 1
        lines[#lines + 1] = { from = from, to = cut }
        from, used, space = cut + 1, 0, nil
        for n = from, i - 1 do used = used + width_of(list[n]) end
      end
      used = used + wide
      if letter == " " then space = i end
    end
  end
  lines[#lines + 1] = { from = from, to = #list }
  return lines
end

-- What is being typed: `list` of letters, and `at`, the letter that the cursor is before.
local function edit_of(state, id, node)
  local value, edit = tostring(node.value or ""), state.edits[id]
  if not edit or edit.given ~= value and edit.text ~= value then
    local list = letters_in((value:gsub("\r\n?", "\n")))
    edit = { list = list, at = #list + 1, first = 1, columns = edit and edit.columns or 60, text = value }
    state.edits[id] = edit
  end
  edit.given = value
  return edit
end
local function cursor_line(edit, lines)
  for i = #lines, 1, -1 do if edit.at >= lines[i].from then return i end end
  return 1
end
local function column_at(edit, line)
  local column = 0
  for n = line.from, edit.at - 1 do column = column + width_of(edit.list[n]) end
  return column
end
-- Goes to the letter of a line that is nearest to a column.
local function to_column(edit, line, column)
  local at, used = line.from, 0
  while at <= line.to and used + width_of(edit.list[at]) <= column do used, at = used + width_of(edit.list[at]), at + 1 end
  -- At the end of a line that goes on below, the cursor would be on the next one.
  if at > line.to and line.to < #edit.list and edit.list[at] ~= "\n" then at = math.max(line.from, line.to) end
  edit.at = at
end
local function replace(self, node, edit, from, to, text)
  local list, new = {}, letters_in(text)
  for i = 1, from - 1 do list[#list + 1] = edit.list[i] end
  for _, letter in ipairs(new) do list[#list + 1] = letter end
  for i = to + 1, #edit.list do list[#list + 1] = edit.list[i] end
  edit.list, edit.at, edit.goal, edit.text = list, from + #new, nil, table.concat(list)
  if node.on_change then node.on_change(self, edit.text) end
  return true
end
local function word_left(edit)
  local at = edit.at
  while at > 1 and edit.list[at - 1]:find("%s") do at = at - 1 end
  while at > 1 and not edit.list[at - 1]:find("%s") do at = at - 1 end
  return at
end
local function word_right(edit)
  local at = edit.at
  while at <= #edit.list and edit.list[at]:find("%s") do at = at + 1 end
  while at <= #edit.list and not edit.list[at]:find("%s") do at = at + 1 end
  return at
end

local function edit_key(self, node, event, state, id)
  local edit, key = edit_of(state, id, node), event.key
  local lines = lines_of(edit.list, edit.columns)
  local row = cursor_line(edit, lines)
  local function go(at) edit.at, edit.goal = math.max(1, math.min(#edit.list + 1, at)), nil return true end
  if key == "enter" or key == "shift+enter" then return replace(self, node, edit, edit.at, edit.at - 1, "\n")
  elseif key == "ctrl+enter" or key == "alt+enter" then
    if node.on_submit then node.on_submit(self, edit.text) end
    return true
  elseif key == "esc" or key == "escape" then state.typing, state.keyboard = nil, true return true
  elseif key == "backspace" then return edit.at == 1 or replace(self, node, edit, edit.at - 1, edit.at - 1, "")
  elseif key == "delete" or key == "ctrl+d" then return edit.at > #edit.list or replace(self, node, edit, edit.at, edit.at, "")
  elseif key == "alt+backspace" or key == "ctrl+w" or key == "ctrl+backspace" then return replace(self, node, edit, word_left(edit), edit.at - 1, "")
  elseif key == "ctrl+u" then return replace(self, node, edit, lines[row].from, edit.at - 1, "")
  elseif key == "ctrl+k" then return replace(self, node, edit, edit.at, lines[row].to, "")
  elseif key == "left" then return go(edit.at - 1)
  elseif key == "right" then return go(edit.at + 1)
  elseif key == "alt+left" or key == "ctrl+left" or key == "alt+b" then return go(word_left(edit))
  elseif key == "alt+right" or key == "ctrl+right" or key == "alt+f" then return go(word_right(edit))
  elseif key == "home" or key == "ctrl+a" then return go(lines[row].from)
  elseif key == "end" or key == "ctrl+e" then
    to_column(edit, lines[row], math.huge)
    edit.goal = nil
    return true
  elseif key == "up" or key == "down" or key == "pageup" or key == "pagedown" then
    local by = ({ up = -1, down = 1, pageup = -(edit.shown or 1), pagedown = edit.shown or 1 })[key]
    local goal = edit.goal or column_at(edit, lines[row])
    if not lines[row + by] and math.abs(by) == 1 then return go(by < 0 and 1 or #edit.list + 1) end
    to_column(edit, lines[math.max(1, math.min(#lines, row + by))], goal)
    edit.goal = goal
    return true
  elseif event.text and event.text ~= "" and not key:find("^ctrl%+") and not key:find("^cmd%+") then
    return replace(self, node, edit, edit.at, edit.at - 1, event.text)
  end
  return false
end

PARTS.textarea = {
  radius = 10, focus = function() return true end, at_once = true,
  height = function(ui, node) return ((node.rows or 4) + 1) * row_points(ui) + (node.title and 22 or 0) end,
  draw = function(ui, node, x, y, width, height, id)
    local c, state, top = ui.colors, ui.state, y + (node.title and 22 or 0)
    if node.title then ui.page:text(x, y + 13, node.title, { size = 12, weight = 600, fill = c.soft, width = width }) end
    local tall = height - (top - y)
    ui.page:rect(x + 0.5, top + 0.5, width - 1, tall - 1, { radius = 8, stroke = c.shade, stroke_width = 1, opacity = c.lit })
    local left, first, columns, rows = cells_in(ui, x + 8, top + 4, width - 16, tall - 8)
    local edit = edit_of(state, id, node)
    edit.columns, edit.shown = math.max(1, columns), math.max(1, rows)
    local lines = lines_of(edit.list, edit.columns)
    local typing, row = state.typing == id, cursor_line(edit, lines)
    if typing and row < edit.first then edit.first = row
    elseif typing and row >= edit.first + edit.shown then edit.first = row - edit.shown + 1 end
    edit.first = math.max(1, math.min(edit.first, #lines - edit.shown + 1))
    state.areas[#state.areas + 1] = { x = x, y = top, width = width, height = tall, id = id, count = #lines }
    state.rows[id] = { first = edit.first, shown = edit.shown, edit = edit }
    local soft, list = style_of("soft" .. c.soft, { fg = c.soft }), {}
    for i = 1, rows do
      local line, letters = lines[edit.first + i - 1], {}
      if #edit.list == 0 and i == 1 then
        for n, letter in ipairs(letters_in(node.placeholder or "")) do letters[n] = { letter, soft } end
      elseif line then
        for n = line.from, line.to do letters[#letters + 1] = { edit.list[n] } end
      end
      list[i] = spans(letters, columns, typing and edit.first + i - 1 == row and math.min(columns - 1, column_at(edit, lines[row])) or nil)
    end
    ui.cells[#ui.cells + 1] = { left = left, top = first, columns = columns, list = list }
    ui.page:button(x, top, width, tall, function(self, at_x, at_y)
      state.keyboard = false
      start_typing(state, id)
      local now = lines[math.floor(at_y / row_points(ui)) - first + edit.first]
      if now then to_column(edit, now, math.max(0, math.floor(at_x / 8) - left)) else edit.at = #edit.list + 1 end
      edit.goal = nil
      self:redraw()
    end)
  end,
  say = function(ui, node, say)
    local state, id = ui.state, ui.ids[node]
    local edit = edit_of(state, id, node)
    local function run() start_typing(state, id) end
    say((node.title or "Text") .. ":", run, node)
    local lines = lines_of(edit.list, math.max(1, math.min(edit.columns, ui.page.columns - 6)))
    local row = state.typing == id and cursor_line(edit, lines)
    for i, line in ipairs(lines) do
      local text = table.concat(edit.list, "", line.from, line.to)
      if i == row then text = table.concat(edit.list, "", line.from, edit.at - 1) .. "_" .. table.concat(edit.list, "", edit.at, line.to) end
      if #edit.list == 0 and not row then text = node.placeholder or "" end
      say("| " .. text, run, node)
    end
  end,
  key = function(self, node, key, state, id) if key == "enter" or key == "space" then start_typing(state, id) self:redraw() return true end end,
  type = edit_key,
  paste = function(self, node, text, state, id)
    local edit = edit_of(state, id, node)
    replace(self, node, edit, edit.at, edit.at - 1, (text:gsub("\r\n?", "\n")))
  end,
}
end

---------------------------------------------------------------------------------------------------
-- Markdown

do
-- Splits a line into pieces, each { text, bold, italic, code, strike, link }.
local function inline(text)
  local list, plain, now, at = {}, "", {}, 1
  local function add(piece, more)
    if plain ~= "" then list[#list + 1] = { plain, bold = now.bold, italic = now.italic, strike = now.strike } plain = "" end
    if piece then list[#list + 1] = { piece, bold = now.bold, italic = now.italic, strike = now.strike, code = more.code, link = more.link } end
  end
  while at <= #text do
    local rest = text:sub(at)
    local ticks = rest:match("^`+")
    local code = ticks and rest:match("^" .. ticks .. "(.-[^`])" .. ticks .. "%f[^`]")
    local image, name, link = rest:match("^(!?)%[([^%]]*)%]%(([^%s%)]+)[^%)]*%)")
    local address = rest:match("^<(https?://[^>%s]+)>")
    local mark = rest:match("^%*%*") or rest:match("^__") or rest:match("^~~") or rest:match("^[%*_]")
    if rest:find("^\\%p") then plain, at = plain .. rest:sub(2, 2), at + 2
    elseif code then
      add(code:match("^ (.*[^ ].*) $") or code, { code = true })
      at = at + #code + 2 * #ticks
    elseif link then
      add(name ~= "" and name or link, image == "" and { link = link } or {})
      at = at + #rest:match("^!?%[[^%]]*%]%([^%)]*%)")
    elseif address then
      add(address, { link = address })
      at = at + #address + 2
    elseif mark then
      local kind = mark == "~~" and "strike" or #mark == 2 and "bold" or "italic"
      local before, after = text:sub(at - 1, at - 1), text:sub(at + #mark, at + #mark)
      if at == 1 then before = "" end
      local within = mark:find("_") and before:find("[%w]") and after:find("[%w]")
      local fits
      if now[kind] == mark then fits = not before:find("%s") and not within
      else fits = not now[kind] and after:find("%S") and not within and text:find(mark, at + #mark, true) end
      if fits then
        add()
        now[kind] = not now[kind] and mark or nil
      else
        plain = plain .. mark
      end
      at = at + #mark
    else
      local some = rest:match("^[^`!%[<%*_~\\]+") or rest:sub(1, 1)
      plain, at = plain .. some, at + #some
    end
  end
  add()
  return list
end

-- The blocks of a text: { kind, pieces or lines }.
local function read_markdown(text)
  local blocks, paragraph, fence = {}, nil, nil
  local function put_down(block) blocks[#blocks + 1], paragraph = block, nil end
  for line in (text:gsub("\r\n?", "\n") .. "\n"):gmatch("(.-)\n") do
    local bare = line:match("^%s*(.-)%s*$")
    local level, head = line:match("^ ? ? ?(#+)%s+(.-)%s*#*%s*$")
    local indent, mark, item = line:match("^(%s*)([%-%*%+])%s+(.*)$")
    if not indent then indent, mark, item = line:match("^(%s*)(%d+[%.%)])%s+(.*)$") end
    if fence then
      if bare:sub(1, #fence.mark) == fence.mark and not bare:find("[^`~]") then fence = nil
      else fence.lines[#fence.lines + 1] = line end
    elseif bare:find("^```") or bare:find("^~~~") then
      fence = { kind = "code", mark = bare:match("^[`~]+"), lines = {} }
      put_down(fence)
    elseif bare == "" then paragraph = nil
    elseif level and #level <= 6 then put_down({ kind = "head", level = #level, text = head })
    elseif bare:gsub("%s", ""):find("^%-%-%-+$") or bare:gsub("%s", ""):find("^%*%*%*+$") then put_down({ kind = "line" })
    elseif bare:find("^>") then
      local said = bare:gsub("^>%s?", "")
      local last = blocks[#blocks]
      if paragraph and paragraph.kind == "quote" and said ~= "" then paragraph.text = paragraph.text .. " " .. said
      else put_down({ kind = "quote", text = said }) paragraph = blocks[#blocks] end
      if last and said == "" then paragraph = nil end
    elseif item then
      local box, rest = item:match("^%[([ xX])%]%s+(.*)$")
      put_down({ kind = "item", deep = math.min(4, math.floor(#indent:gsub("\t", "    ") / 2)), text = rest or item,
        mark = box and (box == " " and "☐" or "☑") or mark:find("%d") and mark or "•" })
      paragraph = blocks[#blocks]
    elseif bare:find("^|.*|$") then
      local last, cells = blocks[#blocks], {}
      for cell in bare:sub(2):gmatch("(.-)|") do cells[#cells + 1] = cell:match("^%s*(.-)%s*$") end
      if not (last and last.kind == "table" and last.open) then
        last = { kind = "table", rows = {}, open = true }
        put_down(last)
      end
      if not bare:find("[^|%-:%s]") then last.ruled = true else last.rows[#last.rows + 1] = cells end
    elseif paragraph then paragraph.text = paragraph.text .. " " .. bare
    else put_down({ kind = "text", text = bare }) paragraph = blocks[#blocks] end
    if not bare:find("^|") and blocks[#blocks] then blocks[#blocks].open = nil end
  end
  for _, block in ipairs(blocks) do if block.text then block.pieces = inline(block.text) end end
  return blocks
end

local MONO = MAC and "Menlo" or "monospace"
local HEADS = { 22, 18, 16, 14, 14, 14 }
local function piece_letters(piece, size, weight)
  return { size = piece.code and size - 1 or size, weight = piece.bold and 700 or weight, italic = piece.italic and true or nil, font = piece.code and MONO or nil }
end
-- Words side by side, in as many lines as they need: { { x, text, o, piece } }.
local function flow(ui, pieces, width, size, weight)
  local lines, line, used = {}, {}, 0
  for _, piece in ipairs(pieces) do
    local o = piece_letters(piece, size, weight)
    local gap = ui.page:measure(" ", o)
    for blank, word in piece[1]:gmatch("(%s*)(%S*)") do
      if blank ~= "" and used > 0 then used = used + gap end
      if word ~= "" then
        local wide = ui.page:measure(word, o)
        -- Only at a space: `**bold**,` is one word.
        if used + wide > width and #line > 0 and blank ~= "" then lines[#lines + 1], line, used = line, {}, 0 end
        local last = line[#line]
        if last and last.piece == piece and blank ~= "" then last.text, last.width = last.text .. " " .. word, used + wide - last.x
        else line[#line + 1] = { x = used, text = word, o = o, piece = piece, width = wide } end
        used = used + wide
      end
    end
  end
  lines[#lines + 1] = line
  return lines
end

-- Where everything goes: a list of { y, height, draw or lines }, and how tall it is.
local function lay_out(ui, node, width)
  local text, seen = tostring(node[1] or ""), ui.state.texts[node]
  if seen and seen.width == width then return seen end
  local size, c, blocks = node.size or 14, ui.colors, ui.state.read[text]
  if not blocks then
    blocks = read_markdown(text)
    ui.state.read[text] = blocks
  end
  local rows, y, last = {}, 0, nil
  local function add(height, row) row.y, row.height = y, height rows[#rows + 1] = row y = y + height end
  for _, block in ipairs(blocks) do
    if last then y = y + (block.kind == "head" and 14 or block.kind == "item" and last.kind == "item" and 3 or 9) end
    last = block
    if block.pieces then
      local big = block.kind == "head" and HEADS[block.level] or size
      local left = block.kind == "item" and 20 + block.deep * 16 or block.kind == "quote" and 14 or 0
      for i, line in ipairs(flow(ui, block.pieces, math.max(20, width - left), big, block.kind == "head" and 700 or nil)) do
        add(math.floor(big * 1.45 + 0.5), { line = line, left = left, size = big, soft = block.kind == "quote", bar = block.kind == "quote",
          mark = i == 1 and block.mark or nil })
      end
    elseif block.kind == "code" then
      local tall = math.floor((size - 1) * 1.45 + 0.5)
      add(#block.lines * tall + 16, { code = block.lines, tall = tall, size = size - 1 })
    elseif block.kind == "line" then add(1, { rule = true })
    elseif block.kind == "table" then
      local count, wide = 0, {}
      for _, cells in ipairs(block.rows) do count = math.max(count, #cells) end
      for i = 1, count do
        wide[i] = 0
        for _, cells in ipairs(block.rows) do wide[i] = math.max(wide[i], ui.page:measure(cells[i] or "", { size = size - 1, weight = 600 }) + 20) end
      end
      local total = 0
      for _, one in ipairs(wide) do total = total + one end
      for i, one in ipairs(wide) do wide[i] = total > width and one * width / total or one end
      for i, cells in ipairs(block.rows) do add(24, { cells = cells, wide = wide, size = size - 1, head = i == 1 and block.ruled }) end
    end
  end
  seen = { rows = rows, height = y, width = width, colors = c }
  ui.state.texts[node] = seen
  return seen
end

PARTS.markdown = {
  height = function(ui, node, width) return lay_out(ui, node, width).height end,
  draw = function(ui, node, x, y, width, _, id)
    local page, c = ui.page, ui.colors
    for _, row in ipairs(lay_out(ui, node, width).rows) do
      local top = y + row.y
      -- What is scrolled away needs no drawing.
      if top + row.height >= 0 and top <= page.height then
        if row.rule then shade(ui, x, top, width, 1, c.line) end
        if row.bar then shade(ui, x, top, 3, row.height, c.lit) end
        if row.code then
          shade(ui, x, top, width, row.height, c.card, 8)
          for i, line in ipairs(row.code) do
            page:text(x + 10, top + 8 + (i - 1) * row.tall + row.size, line:gsub("\t", "    ") .. "", { size = row.size, font = MONO, fill = c.ink, width = width - 20 })
          end
        end
        if row.cells then
          local left = x
          for i, wide in ipairs(row.wide) do
            local words = {}
            for n, piece in ipairs(inline(row.cells[i] or "")) do words[n] = piece[1] end
            page:text(left, top + 16, table.concat(words), { size = row.size, weight = row.head and 600 or nil, fill = row.head and c.soft or c.ink, width = wide - 8 })
            left = left + wide
          end
          shade(ui, x, top + 23, math.min(width, left - x), 1, c.line)
        end
        if row.mark then page:text(x + row.left - 16, top + row.size * 1.08, row.mark, { size = row.size, fill = c.soft, width = 40 }) end
        for _, one in ipairs(row.line or {}) do
          local at, base, link = x + row.left + one.x, top + row.size * 1.08, one.piece.link
          if one.piece.code then shade(ui, at - 3, top + 1, one.width + 6, row.height - 3, c.lit, 4) end
          local color = link and "accent" or row.soft and "soft" or node.color or "ink"
          one.o.fill = color_of(ui, color)
          page:text(at, base, one.text, one.o)
          if link then shade(ui, at, base + 2, one.width, 1, c.lit) end
          if one.piece.strike then shade(ui, at, base - row.size * 0.32, one.width, 1.2, 0.8) end
          if link and node.on_link then press(ui, id, at, top, one.width, row.height, function(self) node.on_link(self, link) end) end
        end
      end
    end
  end,
  say = function(ui, node, say)
    for _, block in ipairs(read_markdown(tostring(node[1] or ""))) do
      if block.pieces then
        local words, link = {}, nil
        for i, piece in ipairs(block.pieces) do
          words[i] = piece[1] .. (piece.link and piece.link ~= piece[1] and " (" .. piece.link .. ")" or "")
          link = link or piece.link
        end
        local before = block.kind == "item" and string.rep("  ", block.deep) .. (({ ["•"] = "-", ["☐"] = "[ ]", ["☑"] = "[x]" })[block.mark] or block.mark) .. " " or block.kind == "quote" and "> " or ""
        for i, line in ipairs(rex.text.wrap(before .. table.concat(words), math.max(20, ui.page.columns - 4))) do
          say(line, i == 1 and link and node.on_link and function(self) node.on_link(self, link) end or nil, node)
        end
      elseif block.kind == "code" then
        for _, line in ipairs(block.lines) do say("    " .. line) end
      elseif block.kind == "table" then
        for _, cells in ipairs(block.rows) do say(table.concat(cells, " | ")) end
      else say("---") end
    end
  end,
}
end

-- On top of all other parts, which wait until it's closed.
PARTS.dialog = {
  floats = true, height = function() return 0 end, draw = function() end,
  say = function(ui, node, say)
    say("== " .. (node.title or "Dialog") .. " ==" .. (node.on_close and "   [x]" or ""), node.on_close, node)
    say(1)
    say_all(ui, node, say)
    say(-1)
  end,
}

---------------------------------------------------------------------------------------------------
-- A terminal in a part

do
-- Rex doesn't tell a block that it closes, so this waits for that outside, and then closes its terminal.
local KEEP = [[
local a, misses, lost = rex.args, 0, 0
local function place_of(id, sessions)
  for _, session in ipairs(sessions) do
    rex.call("session.attach", { session_id = session.session_id })
    local listed = rex.call("session.list_blocks", { session_id = session.session_id })
    for _, block in ipairs(listed and listed.blocks or {}) do if block.block_id == id then return session.session_id end end
  end
end
rex.every(3, function()
  local listed = rex.call("session.list", {})
  local mine = listed and place_of(a.child, listed.sessions or {})
  lost = mine and 0 or lost + 1
  if lost > 1 then os.remove(a.mark) rex.stop(0) end
  if not mine then return end
  local mark = io.open(a.mark, "wb")
  if mark then mark:write(a.child) mark:close() end
  misses = place_of(a.parent, listed.sessions or {}) and 0 or misses + 1
  if misses > 1 then
    rex.call("block.close", { session_id = mine, block_id = a.child })
    os.remove(a.mark)
    rex.stop(0)
  end
end)]]
local SHELL = "com.superlogical.terminal.shell"

-- Text with escape sequences as rows of letters with styles, and where the cursor is, from 0.
local function read_screen(text)
  local rows, column, row, how, key, style = {}, nil, nil, {}, "", nil
  text = text:gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\7\27]*\27\\", "")
  text = text:gsub("\27%[(%d*);?(%d*)H", function(y, x) row, column = (tonumber(y) or 1) - 1, (tonumber(x) or 1) - 1 return "" end)
  local function set(codes)
    local list, i = {}, 1
    for one in (codes == "" and "0" or codes):gmatch("%d+") do list[#list + 1] = tonumber(one) end
    while i <= #list do
      local code = list[i]
      if code == 0 then how = {}
      elseif code == 1 then how.bold = true elseif code == 2 then how.dim = true elseif code == 3 then how.italic = true
      elseif code == 4 then how.underline = true elseif code == 7 then how.reverse = true elseif code == 9 then how.strikethrough = true
      elseif code == 22 then how.bold, how.dim = nil, nil elseif code == 23 then how.italic = nil elseif code == 24 then how.underline = nil
      elseif code == 27 then how.reverse = nil elseif code == 29 then how.strikethrough = nil
      elseif code >= 30 and code <= 37 then how.fg = code - 30 elseif code >= 90 and code <= 97 then how.fg = code - 82
      elseif code >= 40 and code <= 47 then how.bg = code - 40 elseif code >= 100 and code <= 107 then how.bg = code - 92
      elseif code == 39 then how.fg = nil elseif code == 49 then how.bg = nil
      elseif (code == 38 or code == 48) and list[i + 1] == 5 then
        how[code == 38 and "fg" or "bg"] = list[i + 2]
        i = i + 2
      elseif (code == 38 or code == 48) and list[i + 1] == 2 and list[i + 4] then
        how[code == 38 and "fg" or "bg"] = string.format("#%02x%02x%02x", list[i + 2] % 256, list[i + 3] % 256, list[i + 4] % 256)
        i = i + 4
      end
      i = i + 1
    end
    local names, options = {}, {}
    for name, value in pairs(how) do names[#names + 1], options[name] = name .. "=" .. tostring(value), value end
    table.sort(names)
    key = table.concat(names, ",")
    style = key ~= "" and style_of(key, options) or nil
  end
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do
    local letters, at = {}, 1
    while at <= #line do
      local from, to, codes, final = line:find("\27%[([%d;:]*)[%?%d;:]*(%a)", at)
      for _, letter in ipairs(letters_in((line:sub(at, (from or 0) - 1):gsub("%c", "")))) do letters[#letters + 1] = { letter, style } end
      if not from then break end
      if final == "m" then set((codes:gsub(":", ";"))) end
      at = to + 1
    end
    rows[#rows + 1] = letters
  end
  return rows, row, column
end

local function terminal_call(term, method, args)
  local reply, err = rex.call("block.method", { session_id = term.session, block_id = term.block, method = method, args = args or {} })
  if not reply then return nil, tostring(err) end
  return reply.result or reply
end

-- Opens the terminal, or finds the one from before the block was loaded again.
local function open_terminal(self, id, node, term)
  if node.of then
    term.session, term.block = node.of.session_id, node.of.block_id
    return true
  end
  if not self.cache.rexkit_refresh then return nil, "ui.terminal needs a block made with kit.block" end
  local label = ("RexKit " .. self.id .. " " .. id):sub(1, 128)
  local session, blocks = find_session(self.id)
  if not session then return nil, "the block isn't in a session" end
  for _, block in ipairs(blocks) do if block.label == label and block.placement == "detached" then term.block = block.block_id end end
  if not term.block then
    local made, err = rex.call("session.new_block", {
      session_id = session, flavor = SHELL, label = label,
      options = { command = node.command, cwd = node.cwd, env = node.env and next(node.env) and node.env or nil, exit = { on_completion = false } },
    })
    if not made then return nil, tostring(err) end
    term.block = made.block_id
  end
  term.session = session
  local mark = (os.getenv("TMPDIR") or os.getenv("TEMP") or "/tmp"):gsub("[/\\]$", "") .. "/rexkit-keep-" .. term.block:gsub("[^%w]", "-")
  local kept = rex.fs.stat(mark)
  if not kept or rex.time.now() - kept.mtime > 10 then
    -- Only a script can start what outlives the block, so one does that and ends. Then nobody reads what it prints.
    local start = "local ok, err = rex.exec.start(rex.args.command, { detach = true, stdout = false, stderr = false }) if not ok then error(err, 0) end"
    local args = rex.json.encode({ parent = self.id, child = term.block, mark = mark })
    kit.work(self, { lua = start, args = { command = { rex_program(), "do", "--autostart=false", "-e", KEEP, "--args", args } } }, function(_, result)
      if result.error then rex.log("warn", "RexKit: nothing will close the terminal of this block: " .. result.error) end
    end)
  end
  return true
end

-- Reads the terminal again and again while the block shows it: often after a key, and then less and less.
local function follow_terminal(self, id, term)
  if term.timer then return end
  local function look()
    term.timer = nil
    local node = term.node
    if term.drawn < ui_state(self).draws then return end
    if not term.block then
      local ok, err = open_terminal(self, id, node, term)
      if not ok then term.problem = err self:redraw() return end
      term.pace = 0.05
    end
    if not node.of and term.size ~= term.wanted then
      term.size = term.wanted
      terminal_call(term, "resize", { columns = term.columns, rows = term.shown })
    end
    local screen, err = terminal_call(term, "format", { format = "vt", extra_cursor = true, area = { from = { tag = "active", x = 0, y = 0 } } })
    local changed
    if not screen or type(screen.content) ~= "string" then
      changed, term.problem = term.problem == nil, err or "it can't be read"
      term.pace = 1
    elseif screen.content ~= term.content then
      changed, term.problem, term.content = true, nil, screen.content
      term.rows, term.row, term.column = read_screen(screen.content)
    elseif (term.pace or 0) >= 0.8 and not node.of and not term.ended then
      local process = terminal_call(term, "process")
      if process and type(process.last_exit) == "table" and not (type(process.child) == "table" and process.child.pid) then
        term.ended, changed = tonumber(process.last_exit.exit_code) or -1, true
        if node.on_exit then node.on_exit(self, term.ended) end
      end
    end
    term.pace = changed and 0.08 or math.min(1, (term.pace or 0.08) * 1.4)
    if changed then self:redraw() end
    term.timer = self:after(term.pace, look)
  end
  term.timer = self:after(0, look)
end
local function sooner(self, id, term)
  term.pace = 0.03
  if term.timer then term.timer:stop() term.timer = nil end
  follow_terminal(self, id, term)
end

local function terminal_of(ui, node, id)
  local all = ui.block.cache.rexkit_terms or {}
  ui.block.cache.rexkit_terms = all
  local source = describe({ node.command, node.cwd, node.env, node.of and node.of.block_id })
  local term = all[id]
  if not term or term.source ~= source then
    if term and term.block and not term.node.of then
      local old = { session_id = term.session, block_id = term.block }
      ui.block:after(0, function() rex.call("block.close", old) end)
    end
    term = { source = source, rows = {} }
    all[id] = term
  end
  term.node, term.drawn = node, ui.state.draws
  if not os.getenv("REXKIT_PAUSED") then follow_terminal(ui.block, id, term) end
  return term
end
-- The rows to show when there is no space for all: down to the last one with something in it.
local function first_of(term, rows)
  local last = (term.row or -1) + 1
  for i, row in ipairs(term.rows) do if #row > 0 then last = math.max(last, i) end end
  return math.max(0, last - rows)
end
local function start_again(self, id, term)
  local old = { session_id = term.session, block_id = term.block }
  term.block, term.ended, term.content, term.rows, term.size, term.problem = nil, nil, nil, {}, nil, nil
  self:after(0, function(block)
    if old.block_id and not term.node.of then rex.call("block.close", old) end
    sooner(block, id, term)
  end)
  self:redraw()
end
local function begin_in(self, state, id)
  local term = (self.cache.rexkit_terms or {})[id]
  if term and (term.ended or term.problem and not term.block) then start_again(self, id, term) end
  start_typing(state, id)
  self:redraw()
end

PARTS.terminal = {
  fills = true, radius = 10, focus = function(node) return not node.read_only end,
  height = function(ui, node) return (node.rows or 12) * row_points(ui) + row_points(ui) + (node.title and 22 or 0) end,
  draw = function(ui, node, x, y, width, height, id)
    local c, state, top = ui.colors, ui.state, y + (node.title and 22 or 0)
    local typing = state.typing == id
    if node.title or typing then
      local hint = typing and "ctrl+] to leave" or ""
      ui.page:text(x, y + 13, node.title or "", { size = 12, weight = 600, fill = c.soft, width = width - 110 })
      if node.title then ui.page:text(x + width, y + 13, hint, { size = 11, fill = c.soft, align = "right" }) end
    end
    local tall = height - (top - y)
    ui.page:rect(x + 0.5, top + 0.5, width - 1, tall - 1, { radius = 8, stroke = typing and c.accent or c.shade, stroke_width = 1, opacity = not typing and c.lit or nil })
    local left, first, columns, rows = cells_in(ui, x + 6, top + 3, width - 12, tall - 6)
    local term = terminal_of(ui, node, id)
    if columns < 1 or rows < 1 then return end
    term.columns, term.shown, term.wanted = columns, rows, columns .. "x" .. rows
    local from, list = first_of(term, rows), {}
    local note = term.problem or term.ended and "It ended" .. (term.ended ~= 0 and " with " .. term.ended or "") .. "." .. (node.read_only and "" or " Enter starts it again.")
    for i = 1, rows do
      local at = from + i - 1
      if note and i == rows then
        local letters = {}
        for n, letter in ipairs(letters_in(note)) do letters[n] = { letter, style_of("dim", { dim = true }) } end
        list[i] = spans(letters, columns)
      else
        list[i] = spans(term.rows[at + 1] or {}, columns, typing and not note and term.row == at and term.column or nil)
      end
    end
    ui.cells[#ui.cells + 1] = { left = left, top = first, columns = columns, list = list }
    if not node.read_only then ui.page:button(x, top, width, tall, function(self) state.keyboard = false begin_in(self, state, id) end) end
  end,
  say = function(ui, node, say)
    local id = ui.ids[node]
    local term = (ui.block.cache.rexkit_terms or {})[id] or { rows = {} }
    local run = not node.read_only and function(self) begin_in(self, ui.state, id) end or nil
    say((node.title or "Terminal") .. ":" .. (ui.state.typing == id and " (ctrl+] to leave)" or ""), run, node)
    local shown = node.rows or 12
    local from = first_of(term, shown)
    for i = from + 1, math.min(#term.rows, from + shown) do
      local letters = {}
      for n, one in ipairs(term.rows[i]) do letters[n] = one[1] end
      say("| " .. table.concat(letters), run, node)
    end
    if term.problem or term.ended then say("| " .. (term.problem or "It ended with " .. term.ended .. "."), run, node) end
  end,
  key = function(self, _, key, state, id) if key == "enter" or key == "space" then begin_in(self, state, id) return true end end,
  type = function(self, _, event, state, id)
    local term, key = (self.cache.rexkit_terms or {})[id], event.key
    if key == "ctrl+]" then state.typing, state.keyboard = nil, true return true end
    if not term or not term.block then return true end
    -- `rexkit test` presses it so that Rex draws.
    if key == "f12" and os.getenv("REXKIT_SILENT") then return true end
    if term.ended then if key == "enter" then start_again(self, id, term) end return true end
    local typed = event.text and event.text ~= "" and not key:find("^ctrl%+") and not key:find("^alt%+") and not key:find("^cmd%+")
    local _, err = terminal_call(term, "input", { parts = { typed and { text = event.text } or { key = key == "esc" and "escape" or key } } })
    if err then rex.log("warn", "RexKit: the terminal didn't take " .. key .. ": " .. err) end
    sooner(self, id, term)
    return true
  end,
  paste = function(self, _, text, _, id)
    local term = (self.cache.rexkit_terms or {})[id]
    if term and term.block and not term.ended then
      terminal_call(term, "input", { parts = { { paste = text } } })
      sooner(self, id, term)
    end
  end,
}
end


---------------------------------------------------------------------------------------------------

-- What has no part here: `draw(page, x, y, width, height, colors)`, with `height` points, and `say`, the same as text.
PARTS.draw = {
  fills = true,
  height = function() return 60 end,
  draw = function(ui, node, x, y, width, height) if node.draw then node.draw(ui.page, x, y, width, height, ui.colors) end end,
  say = function(_, node, say) if node.say then say(node.say) end end,
}

for name in pairs(PARTS) do
  kit.ui[name] = function(node)
    node = node or {}
    if type(node) ~= "table" then node = { node } end
    if (name == "list" or name == "table") and type(node.items) ~= "table" then node.items = {} end
    if (name == "tabs" or name == "select" or name == "menu") and type(node.items) ~= "table" then error("ui." .. name .. " needs `items`", 2) end
    node.is = name
    return node
  end
end
-- A large text.
function kit.ui.title(node)
  if type(node) ~= "table" then node = { node } end
  node.size, node.weight = node.size or 22, node.weight or 700
  return kit.ui.text(node)
end

-- The parts as lines of text, each { text, places to click }, for where there are no pictures, and for agents and
-- screen readers.
local function as_text(ui, tree)
  local lines, deep = {}, 0
  local function say(what, run, node, under)
    if type(what) == "number" then deep = deep + what return end
    local list = type(what) == "table" and what or { { what, run, node, under } }
    local line, places = string.rep("  ", deep), {}
    for i, one in ipairs(list) do
      if i > 1 then line = line .. "   " end
      local from = rex.text.width(line) + 1
      line = line .. one[1]:gsub("\n", " ")
      if one[2] or one[3] or one[4] then places[#places + 1] = { from = from, to = rex.text.width(line), run = one[2], node = one[3], under = one[4], text = one[1] } end
    end
    lines[#lines + 1] = { line, places }
  end
  speak(ui, tree, say)
  return lines
end
-- What is open or explained, below the line that it belongs to.
local function put_after(lines, node, more)
  for i, line in ipairs(lines) do
    for _, place in ipairs(line[2]) do
      if place.node == node or place.under == node or type(place.under) == "table" and place.under.list == node then
        for n, one in ipairs(more) do table.insert(lines, i + n, one) end
        return
      end
    end
  end
end

-- The dialogs in a tree. The last one is on top.
local function find_floats(node, found)
  for i = 1, table.maxn(node) do
    local one = node[i]
    if type(one) == "table" and one.is then
      if (PARTS[one.is] or {}).floats then found[#found + 1] = one end
      find_floats(one, found)
    end
  end
  return found
end

local function draw_dialog(ui, node)
  local page, state, c, over = ui.page, ui.state, ui.colors, ui.state.over
  -- What is below gets no keys and no clicks, and its text cells would be on top.
  state.order, state.areas, state.spots, ui.cells = {}, {}, {}, {}
  local function close(self) if node.on_close then tell(self, node.on_close) end end
  page:rect(0, 0, page.width, page.height, { fill = "#000000", opacity = 0.55 })
  page:button(0, 0, page.width, page.height, close)
  local width = math.max(1, math.min(node.width or 420, page.width - 24))
  local top = node.title and 38 or 0
  local tall = height_below(ui, node, width - 40) + top + 40
  over.most = math.max(0, tall + 24 - page.height)
  over.scroll = math.max(0, math.min(over.scroll, over.most))
  ui.scroll = over.scroll
  local x, y = (page.width - width) / 2, over.most > 0 and 12 - over.scroll or (page.height - tall) / 2
  page:rect(x, y, width, tall, { fill = c.panel, radius = 16 })
  page:rect(x + 0.5, y + 0.5, width - 1, tall - 1, { radius = 16, stroke = c.shade, stroke_width = 1, opacity = c.lit })
  page:button(x, y, width, tall, function() end)
  if node.title then page:text(x + 20, y + 35, node.title, { size = 16, weight = 700, fill = c.ink, width = width - 70 }) end
  if node.on_close then
    page:svg(string.format('<path d="M %.1f %.1f l 9 9 m 0 -9 l -9 9" stroke="%s" stroke-width="1.8" stroke-linecap="round"/>', x + width - 30, y + 23, c.soft))
    page:button(x + width - 42, y + 11, 32, 32, close)
  end
  put_below(ui, node, x + 20, y + 20 + top, width - 40, tall - 40 - top, over.id)
end

-- A small box beside a part, inside the page.
local function box_at(ui, x, y, above, width, height)
  local page = ui.page
  x = math.max(4, math.min(x, page.width - width - 4))
  if y + height > page.height - 4 and above - height >= 4 then y = above - height end
  y = math.max(4, math.min(y, page.height - height - 4))
  page:rect(x, y, width, height, { fill = ui.colors.panel, radius = 10 })
  page:rect(x + 0.5, y + 0.5, width - 1, height - 1, { radius = 10, stroke = ui.colors.shade, stroke_width = 1, opacity = ui.colors.lit })
  ui.covers[#ui.covers + 1] = { x = x, y = y, width = width, height = height }
  return x, y
end

local function draw_open(ui, spot)
  local page, c, pop, node = ui.page, ui.colors, ui.state.pop, spot.node
  local items, width, one_tall = open_items(pop, node), 0, 30
  for _, item in ipairs(items) do
    local entry = entry_of(pop.context and {} or node, item)
    local note = entry.note or entry.value
    width = math.max(width, page:measure(entry.text or "", { size = 13 }) + (note and page:measure(note, { size = 12 }) + 20 or 0) + 28)
  end
  width = math.min(page.width - 8, math.max(width, pop.context and 120 or math.min(spot.width, 400)))
  pop.shown = math.max(1, math.min(#items, math.floor((page.height - 20) / one_tall)))
  if pop.at and pop.moved then
    if pop.at < pop.first then pop.first = pop.at elseif pop.at >= pop.first + pop.shown then pop.first = pop.at - pop.shown + 1 end
  end
  pop.first, pop.count = math.max(1, math.min(pop.first, #items - pop.shown + 1)), #items
  page:button(0, 0, page.width, page.height, function(self) self.cache.rexkit_ui.pop = nil self:redraw() end)
  local tall = pop.shown * one_tall + 8
  local x, y = box_at(ui, pop.context and pop.x or spot.x, pop.context and pop.y or spot.y + spot.height + 4, pop.context and pop.y or spot.y - 4, width, tall)
  if #items == 0 then page:text(x + 14, y + 24, "Nothing here", { size = 13, fill = c.soft }) end
  for i = pop.first, math.min(#items, pop.first + pop.shown - 1) do
    local entry, top = entry_of(pop.context and {} or node, items[i]), y + 4 + (i - pop.first) * one_tall
    if entry.line then shade(ui, x + 10, top + one_tall / 2, width - 20, 1, c.line)
    else
      if pop.at == i then shade(ui, x + 4, top + 1, width - 8, one_tall - 2, c.lit, 7) end
      local note, right = entry.note or entry.value, x + width - 14
      if note then
        page:text(right, top + 19.5, note, { size = 12, fill = c.soft, align = "right" })
        right = right - page:measure(note, { size = 12 }) - 10
      end
      page:text(x + 14, top + 19.5, entry.text or "", { size = 13, weight = 500, width = right - x - 14,
        fill = entry.off and c.soft or entry.danger and c.red or color_of(ui, entry.color, "ink") })
      page:button(x, top, width, one_tall, function(self) pick(self, node, i) end)
    end
  end
  if #items > pop.shown then shade(ui, x + width - 5, y + 4 + (tall - 8) * (pop.first - 1) / #items, 3, (tall - 8) * pop.shown / #items, c.lit, 1.5) end
end
local function say_open(ui, node)
  local pop, lines = ui.state.pop, {}
  pop.count, pop.shown = #open_items(pop, node), #open_items(pop, node)
  for i, item in ipairs(open_items(pop, node)) do
    local entry = entry_of(pop.context and {} or node, item)
    local text = entry.line and "  ---" or (pop.at == i and "  > " or "  - ") .. (entry.text or "") .. ((entry.note or entry.value) and "  " .. (entry.note or entry.value) or "")
      .. (entry.off and " (off)" or "")
    lines[i] = { text, not entry.line and { { from = 1, to = rex.text.width(text), run = function(self) pick(self, node, i) end, entry = true } } or {} }
  end
  return lines
end

local function tip_lines(ui, text) return wrapped(ui, { text, size = 12 }, 260) end
local function draw_tip(ui, spot)
  local lines, width = tip_lines(ui, spot.node.tip), 0
  for _, line in ipairs(lines) do width = math.max(width, ui.page:measure(line, { size = 12 })) end
  local x, y = box_at(ui, spot.x, spot.y + spot.height + 6, spot.y - 6, width + 24, #lines * 17 + 14)
  for i, line in ipairs(lines) do ui.page:text(x + 12, y + 6 + i * 17 - 4, line, { size = 12, fill = ui.colors.ink }) end
end

-- What is at a place on the page. Of several, the one in the others comes first.
local function spot_at(state, x, y, fits)
  for _, spot in ipairs(state.spots) do
    if x >= spot.x and x < spot.x + spot.width and y >= spot.y and y < spot.y + spot.height and fits(spot.node, spot) then return spot end
  end
end
local function row_at(state, x, y)
  for i = #state.areas, 1, -1 do
    local area = state.areas[i]
    local rows = state.rows[area.id]
    if area.node and rows and x >= area.x and x < area.x + area.width and y >= area.y + area.head and y < area.y + area.height then
      local at = rows.first + math.floor((y - area.y - area.head) / area.tall)
      if at <= area.count and at < rows.first + rows.shown then return at, area end
    end
  end
end
-- Where a row goes that is held at `y`: before which one.
local function gap_at(state, area, y)
  local rows = state.rows[area.id]
  local at = rows.first + math.floor((y - area.y - area.head) / area.tall + 0.5)
  return math.max(rows.first, math.min(at, area.count + 1, rows.first + rows.shown))
end
local function target_of(state)
  local held = state.held
  return held and held.kind == "drag" and held.moved and spot_at(state, held.x, held.y, function(node, spot) return node.on_drop and spot.id ~= held.id end)
end
local function draw_held(ui)
  local page, state, c = ui.page, ui.state, ui.colors
  local held = state.held
  local text
  if held.kind == "row" then
    for _, area in ipairs(state.areas) do
      if area.id == held.id then
        local top = area.y + area.head + (gap_at(state, area, held.y) - state.rows[area.id].first) * area.tall
        page:rect(area.x, top - 1, area.width, 2, { fill = c.accent, radius = 1 })
        if area.node.items[held.from] then text = row_of(area.node, area.node.items[held.from]) text = text.text or tostring((text.cells or text)[1] or "") end
      end
    end
  else
    local to = target_of(state)
    if to then page:rect(to.x, to.y, to.width, to.height, { radius = 12, stroke = c.accent, stroke_width = 2 }) end
    text = held.label
  end
  if not text or text == "" then return end
  local width = math.min(260, page:measure(text, { size = 13, weight = 600 }) + 24)
  local x, y = box_at(ui, held.x + 10, held.y + 8, held.y - 8, width, 30)
  page:text(x + 12, y + 19.5, text, { size = 13, weight = 600, fill = c.ink, width = width - 20 })
end

-- Prints the text cells over the picture, but not where something is on top of them.
local function print_cells(ui, frame)
  local page = ui.page
  local tall = row_points(ui)
  for _, one in ipairs(ui.cells) do
    for i, list in ipairs(one.list) do
      local row, free = one.top + i - 1, true
      for _, cover in ipairs(ui.covers) do
        if cover.y < (row + 1) * tall and cover.y + cover.height > row * tall and cover.x < (one.left + one.columns) * 8 and cover.x + cover.width > one.left * 8 then free = false end
      end
      if free and row >= 0 and row < page.rows then frame:print(page.x + one.left, page.y + row, unpack(list)) end
    end
  end
end

-- Draws parts in `draw`. `kit.block` does this itself for `ui`, with the keys and the mouse. `at` is as for `kit.canvas`.
function kit.show(self, frame, tree, at)
  local state, page = ui_state(self), kit.canvas(self, frame, at)
  if not (tree and tree.is) then error("return one part from `ui`, such as ui.column{ ... }", 0) end
  local ui = { block = self, page = page, colors = kit.colors(), state = state, count = 0, ids = {}, cells = {}, covers = {} }
  state.draws = state.draws + 1
  state.order, state.areas, state.spots, state.texts = {}, {}, {}, {}
  if state.draws % 100 == 0 then state.read = {} end
  -- What is on top gets the focus, and gives it back.
  local dialog = find_floats(tree, {})
  dialog = dialog[#dialog]
  local over_id = dialog and (dialog.id or "dialog")
  if state.over and state.over.id ~= over_id then
    state.focus, state.keyboard = state.over.back, state.over.keyboard
    state.over, state.typing = nil, nil
  end
  if dialog and not state.over then
    state.over = { id = over_id, scroll = 0, most = 0, back = state.focus, keyboard = state.keyboard }
    state.focus, state.typing, state.pop, state.held = nil, nil, nil, nil
  end
  if dialog then state.over.close = dialog.on_close end
  local pad = 16
  local width = math.max(1, page.width - pad * 2)
  local tall = height_of(ui, tree, width)
  state.most = math.max(0, tall + pad * 2 - page.height)
  state.scroll = math.max(0, math.min(state.scroll, state.most))
  ui.scroll = state.scroll
  put(ui, tree, "1", pad, pad - state.scroll, width, math.max(tall, page.height - pad * 2))
  if state.most > 0 then
    shade(ui, page.width - 6, page.height * state.scroll / (page.height + state.most), 4, page.height * page.height / (page.height + state.most), ui.colors.lit, 2)
  end
  if dialog then
    ui.ids[dialog] = over_id
    draw_dialog(ui, dialog)
  end
  if state.typing and not typing_in(state) then state.typing = nil end
  local opened, explained
  for _, spot in ipairs(state.spots) do
    if state.pop and spot.id == state.pop.id then opened = spot end
    if spot.node.tip and (state.tip == spot.id or state.keyboard and state.focus == spot.id) then explained = spot end
  end
  if not opened then state.pop = nil end
  if state.held and state.held.moved and state.held.kind ~= "hold" then draw_held(ui) end
  if opened then draw_open(ui, opened) elseif explained and not state.typing then draw_tip(ui, explained) end

  state.lines, state.height = as_text(ui, dialog or tree), page.height
  if opened then put_after(state.lines, opened.node, say_open(ui, opened.node))
  elseif explained and not state.typing then
    local more = {}
    for i, line in ipairs(tip_lines(ui, explained.node.tip)) do more[i] = { "  (" .. line .. ")", {} } end
    put_after(state.lines, explained.node, more)
  end
  if dialog then
    -- What is below can still be read.
    state.lines[#state.lines + 1] = { "", {} }
    for _, line in ipairs(as_text(ui, tree)) do state.lines[#state.lines + 1] = { line[1], {} } end
  end
  local columns, rows = page:show()
  if columns or rows == "loading" then
    state.flat = nil
    if columns then print_cells(ui, frame) end
    return columns, rows
  end
  -- No pictures here, so the same as text. It has the same keys, and a click on a line does what the part does.
  at = at or {}
  local left, top, high = at.x or 1, at.y or 1, at.height or frame.height
  local focus
  for _, one in ipairs(state.order) do if one.id == state.focus and (state.keyboard or one.id == state.typing) then focus = one.node end end
  state.first = math.max(1, math.min(state.first or 1, #state.lines - high + 1))
  local bold = rex.tui.style{ bold = true }
  for i = 1, math.min(high, #state.lines) do
    local line = state.lines[i + state.first - 1]
    local text, on = rex.text.truncate(line[1], at.width or frame.width), false
    for _, place in ipairs(line[2]) do on = on or focus and place.node == focus end
    frame:print(left, top + i - 1, on and bold(text) or text)
  end
  state.flat = { x = left, y = top, height = high }
  return frame.width, high
end

-- What the parts show, as text.
function kit.text(self)
  local lines = {}
  for i, line in ipairs((self.cache.rexkit_ui or {}).lines or {}) do lines[i] = line[1] end
  return table.concat(lines, "\n")
end

-- The keys while a menu is open.
local function press_open(self, state, event)
  local pop, node, key = state.pop, nil, event.key
  for _, spot in ipairs(state.spots) do if spot.id == pop.id then node = spot.node end end
  local items = node and open_items(pop, node) or {}
  local function usable(i)
    local entry = items[i] ~= nil and entry_of(pop.context and {} or node, items[i])
    return entry and not entry.line and not entry.off and entry
  end
  local by = ({ up = -1, down = 1, home = 1, ["end"] = -1 })[key]
  if by then
    local at = (key == "home" and 0) or (key == "end" and #items + 1) or pop.at or (by > 0 and 0 or #items + 1)
    repeat at = at + by until at < 1 or at > #items or usable(at)
    if items[at] ~= nil then pop.at, pop.moved = at, true end
  elseif key == "enter" or key == "space" then
    if pop.at then pick(self, node, pop.at) end
  elseif event.text and #event.text == 1 and event.text:find("%w") then
    for i = 1, #items do
      local at = ((pop.at or 0) + i - 1) % #items + 1
      local entry = usable(at)
      if entry and (entry.text or ""):sub(1, 1):lower() == event.text:lower() then pop.at, pop.moved = at, true break end
    end
  elseif key == "esc" or key == "escape" or key == "tab" or key == "shift+tab" then
    state.pop = nil
  end
  self:redraw()
  return true
end

-- Gives a key to the parts: Tab to go between them, and what the one with the focus does with it. Returns whether
-- one took it.
function kit.press(self, event)
  local state, key = ui_state(self), event.key
  state.tip = nil
  if state.pop then return press_open(self, state, event) end
  local typing = typing_in(state)
  if typing and PARTS[typing.node.is].type(self, typing.node, event, state, typing.id) then self:redraw() return true end
  local place = state.over or state
  if state.over and (key == "esc" or key == "escape") then
    local close = state.over.close
    if close then tell(self, close) end
    return true
  end
  local at
  for i, one in ipairs(state.order) do if one.id == state.focus then at = i end end
  if key == "tab" or key == "shift+tab" then
    if #state.order == 0 then return false end
    local by = key == "tab" and 1 or -1
    if state.keyboard and not at and state.place then
      -- What had the focus is gone, such as a button that is off now. On from there.
      at = by > 0 and state.place - 1 or state.place
    end
    at = (state.keyboard or typing) and at and (at + by - 1) % #state.order + 1 or at or (by > 0 and 1 or #state.order)
    state.place = at
    state.focus, state.keyboard = state.order[at].id, true
    state.typing = PARTS[state.order[at].node.is].at_once and state.focus or nil
    -- Into view.
    local one = state.order[at]
    if one.top - 16 < place.scroll then place.scroll = one.top - 16
    elseif one.bottom + 16 > place.scroll + (state.height or 0) then place.scroll = one.bottom + 16 - (state.height or 0) end
    self:redraw()
    return true
  end
  -- The keys of a list work without going there first.
  for _, one in ipairs({ state.order[at or 0] or false, unpack(state.order) }) do
    local part = one and PARTS[one.node.is]
    if one and (state.keyboard and one.id == state.focus or part.list) and part.key and part.key(self, one.node, key, state, one.id) then return true end
  end
  local mine = state.order[at or 0]
  if mine and mine.node.menu and (key == "shift+f10" or key == "enter" or key == "space") then
    for _, spot in ipairs(state.spots) do if spot.id == mine.id then open(state, mine.id, mine.node, { x = spot.x + 8, y = spot.y + math.min(spot.height, 40) }) end end
    self:redraw()
    return true
  end
  if key == "enter" and state.over and not mine then
    for _, one in ipairs(state.order) do
      if one.node.kind == "primary" and one.node.on_press then tell(self, one.node.on_press) return true end
    end
  end
  local by = ({ up = -40, down = 40, pageup = -(state.height or 0) * 0.8, pagedown = (state.height or 0) * 0.8 })[key]
  if by and state.flat then
    state.first = (state.first or 1) + (by > 0 and 1 or -1) * (math.abs(by) > 40 and state.flat.height - 1 or 1)
  elseif by and (place.most or 0) > 0 then
    place.scroll = place.scroll + by
  else
    return state.over ~= nil
  end
  self:redraw()
  return true
end

-- Gives pasted text to the part that is being typed in. Returns whether there is one.
function kit.paste(self, event)
  local state = ui_state(self)
  local typing = typing_in(state)
  if not typing or not PARTS[typing.node.is].paste then return false end
  PARTS[typing.node.is].paste(self, typing.node, event.text or "", state, typing.id)
  self:redraw()
  return true
end

-- Moves a row of a list, which the block then has to keep.
function move_row(self, node, from, to)
  if from == to or not node.items[from] or not node.items[to] then return end
  local list = {}
  for i, item in ipairs(node.items) do list[i] = item end
  table.insert(list, to, table.remove(list, from))
  node.items = list
  node.on_move(self, from, to)
  if node.on_select and node.selected then choose(self, node, to) end
  self:redraw()
end

-- On a screen without pictures: a line is what can be clicked, dragged and dropped on.
local function flat_mouse(self, state, event)
  if event.kind == "wheel" then state.first = (state.first or 1) + (event.dy or 0) self:redraw() return true end
  local line = (state.lines or {})[event.y - state.flat.y + (state.first or 1)]
  local x, place = event.x - state.flat.x + 1, nil
  for _, one in ipairs(line and line[2] or {}) do if x >= one.from and x <= one.to then place = one end end
  local under = place and place.under or place and place.node or {}
  if event.kind == "press" and (event.button or "left") == "left" then
    if state.pop then
      if place and place.entry then place.run(self) else state.pop = nil self:redraw() end
      return true
    end
    state.typing = nil
    if under.list or under.drag ~= nil then state.held = { kind = "flat", place = place, under = under, line = event.y } return true end
    if place and place.run then tell(self, place.run) return true end
  elseif event.kind == "press" and event.button == "right" then
    local node = under.list or under
    if not (node.menu or node.tip) then return false end
    if under.list and node.on_select and node.selected ~= under.index then choose(self, node, under.index) end
    for _, spot in ipairs(state.spots) do
      if spot.node == node then if node.menu then open(state, spot.id, node, { x = 0, y = 0 }) else state.tip = spot.id end end
    end
    self:redraw()
    return true
  elseif event.kind == "release" and state.held then
    local held = state.held
    state.held = nil
    if held.line == event.y then
      if held.place.run then tell(self, held.place.run) end
    elseif held.under.list and under.list and under.id == held.under.id then move_row(self, under.list, held.under.index, under.index)
    elseif held.under.drag ~= nil and under.on_drop then tell(self, under.on_drop, held.under.drag) end
    return true
  end
  return state.held ~= nil
end

-- Gives a click, a drag or a turn of the wheel to the parts. Returns whether one took it.
function kit.mouse(self, event)
  local state = ui_state(self)
  if event.kind == "press" then state.tip, state.held = nil, nil end
  if state.flat then return flat_mouse(self, state, event) end
  local shown = (self.cache.rexkit_pages or {}).canvas or {}
  local page, held, button = shown.canvas, state.held, event.button or "left"
  if not page then return false end
  local x, y = (event.x - page.x + 0.5) * 8, (event.y - page.y + 0.5) * page.height / page.rows
  if event.kind == "press" and button == "right" then
    if state.pop then state.pop = nil self:redraw() return true end
    local spot = spot_at(state, x, y, function(node) return node.menu or node.tip end)
    if not spot then return false end
    local at, area = row_at(state, x, y)
    -- The menu of a list is about the row that was clicked.
    if at and area.id == spot.id and spot.node.on_select and spot.node.selected ~= at then choose(self, spot.node, at) end
    state.keyboard = false
    if spot.node.menu then open(state, spot.id, spot.node, { x = x, y = y }) else state.tip = spot.id end
    self:redraw()
    return true
  elseif event.kind == "press" and button == "left" then
    if state.pop then return kit.click(self, event) end
    state.typing = nil
    local at, area = row_at(state, x, y)
    local spot = spot_at(state, x, y, function(node) return node.drag ~= nil end)
    if at and area.node.on_move then
      state.held = { kind = "row", id = area.id, from = at, x = x, y = y, event = event }
      return true
    elseif spot then
      state.held = { kind = "drag", id = spot.id, value = spot.node.drag, label = spot.node.drag_label or type(spot.node.drag) == "string" and spot.node.drag or "",
        x = x, y = y, event = event }
      return true
    end
    for i = #(shown.buttons or {}), 1, -1 do
      local one = shown.buttons[i]
      if x >= one.x and x < one.x + one.width and y >= one.y and y < one.y + one.height then
        if one.hold then state.held = { kind = "hold", id = one.id, x = x, y = y } end
        break
      end
    end
    local took = kit.click(self, event)
    self:redraw()
    return took
  elseif event.kind == "move" or event.kind == "release" then
    if not held then return false end
    local done = event.kind == "release"
    held.moved = held.moved or math.abs(x - held.x) >= 8 or math.abs(y - held.y) >= page.height / page.rows
    held.x, held.y = x, y
    if done then state.held = nil end
    if held.kind == "hold" then
      for _, one in ipairs(shown.buttons or {}) do if one.id == held.id and one.hold then one.hold(self, x, y, done) break end end
    elseif done and not held.moved then kit.click(self, held.event)
    elseif done and held.kind == "row" then
      for _, area in ipairs(state.areas) do
        if area.id == held.id then
          local to = gap_at(state, area, y)
          move_row(self, area.node, held.from, to > held.from and to - 1 or to)
        end
      end
    elseif done then
      local to = spot_at(state, x, y, function(node, spot) return node.on_drop and spot.id ~= held.id end)
      if to then tell(self, to.node.on_drop, held.value) end
    end
    self:redraw()
    return true
  end
  if event.kind ~= "wheel" or not event.dy or event.dy == 0 then return false end
  local much = (event.dy > 0 and 1 or -1) * math.max(1, math.floor(math.abs(event.dy) + 0.5))
  if state.pop then
    state.pop.first, state.pop.moved = state.pop.first + much, nil
    self:redraw()
    return true
  end
  for _, area in ipairs(state.areas) do
    local rows = state.rows[area.id]
    if x >= area.x and x < area.x + area.width and y >= area.y and y < area.y + area.height and rows and area.count > rows.shown then
      rows.first = rows.first + much
      if rows.edit then rows.edit.first, state.typing = rows.first, state.typing ~= area.id and state.typing or nil end
      self:redraw()
      return true
    end
  end
  local place = state.over or state
  if (place.most or 0) == 0 then return state.over ~= nil end
  place.scroll = place.scroll + event.dy * 16
  self:redraw()
  return true
end

---------------------------------------------------------------------------------------------------
-- Settings, and saved data from earlier versions

local settings_of = {}
local function settings_file(name) return ROOT .. "/rexkit/settings/" .. name:gsub("[^%w._-]", "_") .. ".json" end

local function read_settings(spec)
  local saved = settings_of[spec.name]
  if saved then return saved end
  local file = io.open(settings_file(spec.name), "rb")
  local fine, mine = pcall(rex.json.decode, file and file:read("*a") or "{}")
  if file then file:close() end
  saved = {}
  for _, one in ipairs(spec.settings) do
    -- The user's choice, or else what the configuration says, or what the block does.
    for _, from in ipairs{ fine and type(mine) == "table" and mine or {}, type(rex.settings) == "table" and rex.settings or {}, { [one.key] = one.value } } do
      if type(from[one.key]) == type(one.value) then saved[one.key] = from[one.key] break end
    end
  end
  settings_of[spec.name] = saved
  return saved
end

-- The block's settings, by their `key`.
function kit.settings(self)
  return self.cache.rexkit_settings and self.cache.rexkit_settings() or {}
end

local function change_setting(self, spec, key, value)
  local now = read_settings(spec)
  now[key] = value
  for _, dir in ipairs{ "/rexkit", "/rexkit/settings" } do
    if not rex.fs.stat(ROOT .. dir) then rex.fs.mkdir(ROOT .. dir) end
  end
  local file, problem = io.open(settings_file(spec.name), "wb")
  if file then file:write(rex.json.encode(now)) file:close() else rex.log("warn", "RexKit can't save the settings: " .. tostring(problem)) end
  if spec.on_settings then spec.on_settings(self, now) end
  kit.refresh(self)
  self:redraw()
end

local function settings_page(spec)
  local ui, now, rows = kit.ui, read_settings(spec), { gap = 18 }
  for _, one in ipairs(spec.settings) do
    local value, control = now[one.key], nil
    local function set(self, to) change_setting(self, spec, one.key, to) end
    if one.choices then
      local at, names = 1, {}
      for i, choice in ipairs(one.choices) do
        names[i] = tostring((one.names or {})[i] or choice)
        if choice == value then at = i end
      end
      control = ui.column{ gap = 8, ui.text{ one.title or one.key }, ui.tabs{ id = one.key, items = names, selected = at, on_select = function(self, i) set(self, one.choices[i]) end } }
    elseif type(value) == "boolean" then
      control = ui.switch{ one.title or one.key, id = one.key, on = value, on_change = set }
    elseif type(value) == "number" then
      local step = one.step or 1
      local function by(much) return function(self) set(self, math.max(one.min or -math.huge, math.min(one.max or math.huge, value + much))) end end
      control = ui.row{ ui.text{ one.title or one.key, grow = true }, ui.button{ "−", id = one.key .. " less", off = value <= (one.min or -math.huge), on_press = by(-step) },
        ui.text{ short(value) .. (one.unit and " " .. one.unit or ""), width = 64, align = "center", weight = 600 },
        ui.button{ "+", id = one.key .. " more", off = value >= (one.max or math.huge), on_press = by(step) } }
    else
      control = ui.input{ title = one.title or one.key, id = one.key, value = value, placeholder = one.placeholder, on_change = set }
    end
    rows[#rows + 1] = one.note and ui.column{ gap = 6, control, ui.text{ one.note, size = 12, color = "soft", wrap = true } } or control
  end
  return ui.column{
    gap = 14,
    ui.row{ ui.title{ spec.title .. " settings", grow = true }, ui.button{ "Done", id = "done", kind = "primary", on_press = function(self) self.cache.rexkit_setting = nil end } },
    ui.card{ ui.column(rows) },
  }
end

-- Brings saved data to the block's `version`, one step after the other. If one fails, the data stays as it was.
local function upgrade(self, spec)
  local state = self.state
  if not spec.version or type(state) ~= "table" or next(state) == nil then return end
  local from = tonumber(state.rexkit_version) or 1
  if from >= spec.version then return end
  local copy = rex.json.decode(rex.json.encode(state))
  for version = from + 1, spec.version do
    local step = (spec.upgrade or {})[version]
    if step then
      local fine, next_one = pcall(step, copy)
      if not fine or next_one ~= nil and type(next_one) ~= "table" then
        self.cache.rexkit_stuck = "Version " .. from .. " of this block saved it: " .. tostring(fine and "`upgrade` has to return a table" or next_one)
        rex.log("error", "RexKit can't upgrade the saved data. " .. self.cache.rexkit_stuck)
        return
      end
      copy = next_one or copy
    end
  end
  copy.rexkit_version = spec.version
  self.state = copy
end
local function stamp(self, spec)
  if spec.version and not self.cache.rexkit_stuck and type(self.state) == "table" and self.state.rexkit_version ~= spec.version
    and (tonumber(self.state.rexkit_version) or 0) < spec.version then
    self.state.rexkit_version = spec.version
  end
end

-- The blocks in this session that take `topic`, or all actions without one. Not for `draw`.
-- Returns a list of { block_id, session_id, label, flavor, topic, title }.
function kit.receivers(self, topic)
  local found = {}
  local session_id, blocks = find_session(self.id)
  for _, block in ipairs(blocks or {}) do
    if block.block_id ~= self.id and block.creator_name ~= "com.superlogical.terminal" then
      local reply = rex.call("block.method", {
        session_id = session_id,
        block_id = block.block_id,
        method = "block_actions",
        args = {},
      })
      reply = reply and (reply.result or reply)
      for _, action in ipairs(reply and reply.actions or {}) do
        if not topic or action.topic == topic then
          found[#found + 1] = {
            block_id = block.block_id,
            session_id = session_id,
            label = block.label,
            flavor = block.flavor,
            topic = action.topic,
            title = action.title,
          }
        end
      end
    end
  end
  return found
end

-- Sends `data` to one of the `kit.receivers`. Returns true, or nil and an error message.
function kit.send(self, receiver, data)
  local reply, err = rex.call("block.method", {
    session_id = receiver.session_id,
    block_id = receiver.block_id,
    method = "block_message",
    args = { topic = receiver.topic, data = rex.json.encode(data), from = self.id },
  })
  if reply then return true end
  return nil, err
end

-- Asks one of the `kit.receivers`, and returns its answer, or nil and an error message. Not for `draw`,
-- and not for `run` in `accepts`: two blocks that ask each other there wait for nothing.
function kit.ask(self, receiver, data)
  local reply, err = rex.call("block.method", {
    session_id = receiver.session_id,
    block_id = receiver.block_id,
    method = "block_message",
    args = { topic = receiver.topic, data = rex.json.encode(data or rex.json.null), from = self.id },
  })
  if not reply then return nil, tostring(err) end
  local answer = (reply.result or reply).answer
  if type(answer) ~= "string" then return nil, "it has no answer" end
  local ok, value = pcall(rex.json.decode, answer)
  if not ok or value == nil then return nil, "its answer isn't JSON" end
  return value
end

---------------------------------------------------------------------------------------------------
-- Sound

-- The kit's own sounds: notes with a pitch, when they start and how long they ring, in seconds.
local SOUNDS = {
  done = { { 659, 0, 0.35 }, { 988, 0.12, 0.6 } },
  error = { { 311, 0, 0.3 }, { 220, 0.16, 0.55 } },
  message = { { 880, 0, 0.3 } },
  attention = { { 784, 0, 0.25 }, { 784, 0.2, 0.25 }, { 1047, 0.4, 0.6 } },
}
local LONGEST = 10 -- seconds, also for a file
local PHONE = "com.superlogical.rex.speaker" -- what macOS calls Rex Speaker
local made_sounds, last_sound = {}, {}

-- A sound of the kit as a WAV file. It's made once for each plugin.
local function make_sound(name)
  if made_sounds[name] and rex.fs.stat(made_sounds[name]) then return made_sounds[name] end
  local rate, total = 22050, 0
  for _, note in ipairs(SOUNDS[name]) do total = math.max(total, note[2] + note[3]) end
  local samples = {}
  for i = 0, math.floor(total * rate) - 1 do
    local at, value = i / rate, 0
    for _, note in ipairs(SOUNDS[name]) do
      local t = at - note[2]
      if t >= 0 and t < note[3] then
        -- A soft start and end, so that it doesn't click.
        local loud = math.min(1, t / 0.008) * math.exp(-5 * t / note[3]) * math.min(1, (note[3] - t) / 0.03)
        local turn = 2 * math.pi * note[1] * t
        value = value + loud * (math.sin(turn) + 0.25 * math.sin(2 * turn))
      end
    end
    local sample = math.floor(math.max(-1, math.min(1, value * 0.4)) * 32767)
    if sample < 0 then sample = sample + 65536 end
    samples[#samples + 1] = string.char(sample % 256, math.floor(sample / 256))
  end
  local data = table.concat(samples)
  local function number(value, bytes)
    local text = ""
    for _ = 1, bytes do
      text, value = text .. string.char(value % 256), math.floor(value / 256)
    end
    return text
  end
  local path = os.tmpname()
  local file, err = io.open(path, "wb")
  if not file then return nil, tostring(err) end
  file:write("RIFF", number(36 + #data, 4), "WAVEfmt ", number(16, 4), number(1, 2), number(1, 2),
    number(rate, 4), number(rate * 2, 4), number(2, 2), number(16, 2), "data", number(#data, 4), data)
  file:close()
  made_sounds[name] = path
  return path
end

-- Whether a phone, or another device, plays what this computer sends to Rex Speaker now.
local function phone_listens()
  local sessions = rex.call("session.list", {})
  for _, session in ipairs(sessions and sessions.sessions or {}) do
    local listed = rex.call("session.list_blocks", { session_id = session.session_id })
    for _, block in ipairs(listed and listed.blocks or {}) do
      if block.flavor == "com.superlogical.audio.speaker" then
        local reply = rex.call("block.method", {
          session_id = session.session_id, block_id = block.block_id, method = "status", args = {},
        })
        local status = reply and (reply.result or reply) or {}
        if status.ready and type(status.source) == "table" and status.source.streaming then return true end
      end
    end
  end
  return false
end

-- Plays through Rex Speaker, and leaves the Mac's own output as it is.
local PLAY_ON_PHONE = [[
ObjC.import("AppKit");
function run(a) {
  const sound = $.NSSound.alloc.initWithContentsOfFileByReference(a[0], true);
  if (sound.isNil()) return;
  sound.playbackDeviceIdentifier = a[1];
  sound.play;
  delay(Math.min(sound.duration + 0.5, +a[2]));
}]]
-- On Linux, Rex makes Rex Speaker the default output while a phone listens.
local PLAY_ON_LINUX = [[
for one in pw-play paplay aplay; do
  if command -v $one >/dev/null; then exec timeout "$2" $one "$1"; fi
done]]
local PLAY_ON_WINDOWS = "$p = New-Object System.Media.SoundPlayer $env:REXKIT_SOUND; $p.Load(); $p.Play(); "
  .. "Start-Sleep -Seconds " .. LONGEST

local linux_can_play
local function sound_command(path, phone)
  if WINDOWS then return { "powershell", "-NoProfile", "-NonInteractive", "-Command", PLAY_ON_WINDOWS } end
  if rex.fs.stat("/usr/bin/afplay") then
    if not phone then return { "/usr/bin/afplay", "-t", tostring(LONGEST), path } end
    return { "/usr/bin/osascript", "-l", "JavaScript", "-e", PLAY_ON_PHONE, path, PHONE, tostring(LONGEST) }
  end
  if linux_can_play == nil then
    local found = rex.exec({ "/bin/sh", "-c", "command -v pw-play || command -v paplay || command -v aplay" }, { timeout = 3 })
    linux_can_play = found ~= nil and found.code == 0
  end
  if not linux_can_play then return nil, "this needs pw-play, paplay or aplay" end
  return { "/bin/sh", "-c", PLAY_ON_LINUX, "rexkit", path, tostring(LONGEST) }
end

-- Plays a short sound: "done", "error", "message" or "attention", or the whole path of a sound file. It comes
-- out of a phone that listens through Rex, or else out of the computer that the block runs on. Returns
-- "phone" or "computer", or nil and why it's silent. The user can turn it off for all blocks with
-- `rexkit sound off`, and for one with its option `sound = false`. Not for `draw`.
function kit.sound(self, sound)
  if self.options and self.options.sound == false or rex.fs.stat(ROOT .. "/rexkit/quiet") then
    return nil, "sound is off"
  end
  sound = sound or "done"
  local now = rex.time.monotonic()
  -- Several at once are only louder.
  if now - (last_sound[sound] or -1) < 0.3 then return nil, "it's already playing" end
  local path, err = sound, nil
  if SOUNDS[sound] then
    path, err = make_sound(sound)
    if not path then return nil, err end
  else
    local home = os.getenv("HOME") or os.getenv("USERPROFILE")
    if home and path:find("^~[/\\]") then path = home .. path:sub(2) end
    if not whole_path(path) then return nil, "there is no sound " .. sound .. ". A file needs its whole path" end
    if not rex.fs.stat(path) then return nil, "there is no file " .. path end
  end
  local phone = not WINDOWS and phone_listens()
  local command, problem = sound_command(path, phone)
  -- `rexkit check` and `try` are silent, but say the same.
  if os.getenv("REXKIT_SILENT") then return phone and "phone" or "computer" end
  if not command then return nil, problem end
  last_sound[sound] = now
  if self.cache and self.cache.rexkit_refresh then
    -- Rex stops what a block starts when its callback ends, and doesn't let it detach a program.
    kit.work(self, { command = command, env = { REXKIT_SOUND = path }, timeout = LONGEST + 20 }, function(_, result)
      if result.error then rex.log("warn", "RexKit can't play a sound: " .. result.error) end
    end)
    return phone and "phone" or "computer"
  end
  local started, failed = rex.exec.start(command, { detach = true, env = { REXKIT_SOUND = path } })
  if not started then return nil, tostring(failed) end
  return phone and "phone" or "computer"
end

---------------------------------------------------------------------------------------------------
-- Asking the user on any device, speaking, and listening

do
-- What `kit.prompt` and `kit.listen` wait for in a test, which `answer:TEXT` answers.
local function wait_for_test(self, kind, done, question)
  local all = self.cache.rexkit_asked or {}
  self.cache.rexkit_asked = all
  local one = { kind = kind, done = done, question = question }
  all[#all + 1] = one
  local function remove() for i, other in ipairs(all) do if other == one then table.remove(all, i) end end end
  return { running = function() for _, other in ipairs(all) do if other == one then return true end end return false end, cancel = remove, stop = remove }
end

-- Asks the user a question in the Rex app on every device they have open, such as a phone. The first answer
-- counts, and closes it on the others. `question` is a text, or a table with `title`, `items` to choose from,
-- `multiple`, `allow_other`, `placeholder`, `value`, `confirm`, and `timeout` in seconds (300). Calls
-- `done(self, answer, why)`: the answer is the text, or the item's `id`, or several of them. It's nil if there is none,
-- and `why` is "cancelled", "timeout", "no_client", "unsupported", "busy" or "failed", with a sentence after it.
-- Returns the same as `kit.work`. Not for `draw`.
function kit.prompt(self, question, done)
  if type(question) ~= "table" then question = { title = tostring(question) } end
  if type(question.title) ~= "string" then error("kit.prompt needs a title", 2) end
  if os.getenv("REXKIT_TEST") then return wait_for_test(self, "prompt", done, question) end
  local wait = math.min(3600, question.timeout or 300)
  local command = {
    rex_program(), "do", "--autostart=false", "--timeout", math.ceil(wait + 30) .. "s", "--json", PROMPT,
    "--args", rex.json.encode({ question = rex.json.encode(question) }),
  }
  return kit.work(self, { command = command, timeout = wait + 60 }, function(block, result)
    local fine, reply = pcall(rex.json.decode, result.text or "")
    if not fine or type(reply) ~= "table" then
      local problem = result.error or "Rex didn't answer"
      if problem:find("not found") or problem:find("no action") or problem:find("unknown") then problem = "install this block again with a later rexkit" end
      return done(block, nil, "failed", problem)
    end
    local answer = reply.answer
    if answer == rex.json.null then answer = nil end
    done(block, answer, answer == nil and (reply.why or "failed") or nil, reply.detail)
  end)
end

local SAY_MAC = [[
f=$(mktemp -t rexkit) || exit 1
trap 'rm -f "$f" "$f.aiff"' EXIT
trap 'exit 143' TERM INT
printf %s "$REXKIT_TEXT" | /usr/bin/say ${1:+-v "$1"} ${2:+-r "$2"} -o "$f.aiff" -f - || exit 1
if [ -n "$3" ]; then /usr/bin/osascript -l JavaScript -e "$4" "$f.aiff" "$3" 3600 & else /usr/bin/afplay "$f.aiff" & fi
wait $!]]
local SAY_LINUX = [[
if ! command -v espeak-ng >/dev/null; then
  command -v spd-say >/dev/null || { echo "this needs espeak-ng or spd-say" >&2; exit 1; }
  exec spd-say --wait -- "$REXKIT_TEXT"
fi
f=$(mktemp) || exit 1
trap 'rm -f "$f"' EXIT
trap 'exit 143' TERM INT
printf %s "$REXKIT_TEXT" | espeak-ng ${1:+-v "$1"} ${2:+-s "$2"} --stdin -w "$f" || exit 1
for one in pw-play paplay aplay; do
  if command -v $one >/dev/null; then $one "$f" & wait $!; exit; fi
done
echo "this needs pw-play, paplay or aplay" >&2; exit 1]]
local SAY_WINDOWS = "$ErrorActionPreference = 'Stop'; Add-Type -AssemblyName System.Speech; $s = New-Object System.Speech.Synthesis.SpeechSynthesizer; "
  .. "if ($env:REXKIT_VOICE) { $s.SelectVoice($env:REXKIT_VOICE) }; if ($env:REXKIT_RATE) { $s.Rate = [math]::Max(-10, [math]::Min(10, [int](([double]$env:REXKIT_RATE - 180) / 20))) }; "
  .. "$s.Speak($env:REXKIT_TEXT)"

-- Says a text aloud, on a phone that listens through Rex, or else on the computer that the block runs on. A new text
-- ends the one before. `options` can have `voice`, `rate` in words a minute, and `done(self, err)`, called at the end.
-- Returns the same as `kit.work`, with `where`, "phone" or "computer". Or nil and why it's silent: `rexkit sound off`
-- and the option `sound = false` count here too. Not for `draw`.
function kit.say(self, text, options)
  options = options or {}
  text = tostring(text):sub(1, 20000)
  if self.options and self.options.sound == false or rex.fs.stat(ROOT .. "/rexkit/quiet") then return nil, "sound is off" end
  if self.cache.rexkit_saying then self.cache.rexkit_saying.cancel() end
  local phone = not WINDOWS and phone_listens()
  local job
  local function ended(block, result)
    if block.cache.rexkit_saying == job then block.cache.rexkit_saying = nil end
    if options.done then options.done(block, result.error) end
  end
  if os.getenv("REXKIT_SILENT") then
    local going = true
    job = { running = function() return going end, cancel = function() going = false end }
    self:after(0, function(block) if going then going = false ended(block, {}) end end)
  else
    local voice, rate = tostring(options.voice or ""), options.rate and tostring(math.floor(options.rate)) or ""
    local command
    if WINDOWS then command = { "powershell", "-NoProfile", "-NonInteractive", "-Command", SAY_WINDOWS }
    elseif rex.fs.stat("/usr/bin/say") then command = { "/bin/sh", "-c", SAY_MAC, "rexkit", voice, rate, phone and PHONE or "", PLAY_ON_PHONE }
    else command = { "/bin/sh", "-c", SAY_LINUX, "rexkit", voice, rate } end
    job = kit.work(self, { command = command, env = { REXKIT_TEXT = text, REXKIT_VOICE = voice, REXKIT_RATE = rate } }, ended)
  end
  job.where = phone and "phone" or "computer"
  self.cache.rexkit_saying = job
  return job
end

-- Listens and writes down what it hears, with Apple's own model, on this Mac: nothing is sent anywhere. It's built
-- once, because only Swift can use that. A line that starts with ~ is what it has so far, and = is the end.
local HEAR = [=[
import AVFoundation
import CoreAudio
import Foundation
import Speech

func fail(_ text: String) -> Never {
  FileHandle.standardError.write(Data((text + "\n").utf8))
  exit(2)
}
func tell(_ mark: String, _ text: String) {
  let line = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
  FileHandle.standardOutput.write(Data((mark + line + "\n").utf8))
}

func device(_ uid: String) -> AudioDeviceID? {
  var id = AudioDeviceID(0)
  var size = UInt32(MemoryLayout<AudioDeviceID>.size)
  var name = uid as CFString
  var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
    mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  let status = withUnsafeMutablePointer(to: &name) {
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
  }
  return status == noErr && id != 0 ? id : nil
}

final class Turn: @unchecked Sendable {
  private let lock = NSLock()
  private var last = Date(), spoke = false, over = false
  func heard() { lock.withLock { last = Date(); spoke = true } }
  func quiet() -> (seconds: Double, spoke: Bool) { lock.withLock { (Date().timeIntervalSince(last), spoke) } }
  func end() -> Bool { lock.withLock { defer { over = true }; return !over } }
}

@available(macOS 26, *)
func hear(_ o: [String: String]) async throws {
  let wanted = Locale(identifier: o["language"] ?? Locale.current.identifier)
  guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else { fail("macOS can't write down this language: \(wanted.identifier)") }
  let writer = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
  if let load = try await AssetInventory.assetInstallationRequest(supporting: [writer]) { try await load.downloadAndInstall() }
  let analyzer = SpeechAnalyzer(modules: [writer])
  let turn = Turn()
  let results = Task { () -> String in
    var whole = ""
    for try await result in writer.results {
      let text = String(result.text.characters)
      if !text.trimmingCharacters(in: .whitespaces).isEmpty { turn.heard() }
      if result.isFinal { whole += text }
      tell("~", result.isFinal ? whole : whole + text)
    }
    return whole
  }
  if let path = o["file"] {
    if let end = try await analyzer.analyzeSequence(from: AVAudioFile(forReading: URL(fileURLWithPath: path))) { try await analyzer.finalizeAndFinish(through: end) }
    else { await analyzer.cancelAndFinishNow() }
    tell("=", try await results.value)
    return
  }
  guard await AVCaptureDevice.requestAccess(for: .audio) else { fail("allow Rex to use the microphone in System Settings > Privacy & Security > Microphone") }
  let engine = AVAudioEngine()
  if let uid = o["device"] {
    guard var id = device(uid), let unit = engine.inputNode.audioUnit else { fail("Rex Microphone isn't installed. See: rex microphone status") }
    guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
    else { fail("macOS can't record from Rex Microphone") }
  }
  let from = engine.inputNode.outputFormat(forBus: 0)
  guard from.sampleRate > 0, let to = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [writer]), let converter = AVAudioConverter(from: from, to: to)
  else { fail("there is no microphone") }
  let (stream, feed) = AsyncStream<AnalyzerInput>.makeStream()
  engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: from) { buffer, _ in
    let room = AVAudioFrameCount(Double(buffer.frameLength) * to.sampleRate / from.sampleRate) + 64
    guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: room) else { return }
    var given = false
    converter.convert(to: out, error: nil) { _, status in
      status.pointee = given ? .noDataNow : .haveData
      defer { given = true }
      return given ? nil : buffer
    }
    if out.frameLength > 0 { feed.yield(AnalyzerInput(buffer: out)) }
  }
  engine.prepare()
  try engine.start()
  tell("~", "")
  try await analyzer.start(inputSequence: stream)
  let silence = Double(o["silence"] ?? "") ?? 1.5, limit = Double(o["timeout"] ?? "") ?? 60
  let began = Date()
  while true {
    try await Task.sleep(for: .milliseconds(100))
    let now = turn.quiet()
    if now.spoke && now.seconds > silence || !now.spoke && now.seconds > max(8, silence) || Date().timeIntervalSince(began) > limit { break }
    if let stop = o["stop"], FileManager.default.fileExists(atPath: stop) { break }
  }
  engine.inputNode.removeTap(onBus: 0)
  engine.stop()
  feed.finish()
  try await analyzer.finalizeAndFinishThroughEndOfInput()
  tell("=", try await results.value)
}

@main struct Hear {
  static func main() async {
    var o: [String: String] = [:]
    var at = 1
    while at + 1 < CommandLine.arguments.count { o[CommandLine.arguments[at]] = CommandLine.arguments[at + 1]; at += 2 }
    guard #available(macOS 26, *) else { fail("listening needs macOS 26 or later") }
    do { try await hear(o) } catch { fail(error.localizedDescription) }
  }
}
]=]
local HEAR_MAC = [[
root=$1 name=$2; shift 2
program=$root/$name
if [ ! -x "$program" ]; then
  [ "$(/usr/bin/sw_vers -productVersion | /usr/bin/cut -d. -f1)" -ge 26 ] || { echo "listening needs macOS 26 or later" >&2; exit 2; }
  /usr/bin/xcode-select -p >/dev/null 2>&1 || { echo "listening needs Apple's command line tools: xcode-select --install" >&2; exit 2; }
  mkdir -p "$root" && dir=$(mktemp -d "$root/hear.XXXXXX") || exit 2
  trap 'rm -rf "$dir"' EXIT
  printf %s "$REXKIT_HEAR" > "$dir/hear.swift"
  /usr/bin/xcrun swiftc -parse-as-library -O "$dir/hear.swift" -o "$dir/hear" > "$dir/log" 2>&1 || { /usr/bin/grep -m1 error "$dir/log" >&2; exit 2; }
  mv -f "$dir/hear" "$program"
  rm -rf "$dir"
fi
exec "$program" "$@"]]
-- With a program of the user's own, `rexkit/listen`, which gets the path of a WAV file and prints the text.
local HEAR_LINUX = [[
listen=$1 file=$2 stop=$3 limit=$4 language=$5
[ -x "$listen" ] || { echo "listening needs a program that writes down speech at $listen. See RexKit's docs on voice" >&2; exit 2; }
if [ -z "$file" ]; then
  dir=$(mktemp -d) || exit 2
  trap 'rm -rf "$dir"' EXIT
  file=$dir/heard.wav
  if command -v pw-record >/dev/null; then pw-record --rate 16000 --channels 1 --format s16 "$file" & 
  elif command -v parecord >/dev/null; then parecord --rate=16000 --channels=1 --format=s16le --file-format=wav "$file" &
  elif command -v arecord >/dev/null; then arecord -q -f S16_LE -r 16000 -c 1 "$file" &
  else echo "listening needs pw-record, parecord or arecord" >&2; exit 2; fi
  recorder=$!
  trap 'kill $recorder 2>/dev/null; rm -rf "$dir"' EXIT
  trap 'exit 143' TERM INT
  echo "~"
  ticks=0
  while [ "$ticks" -lt "$((limit * 5))" ] && [ ! -e "$stop" ] && kill -0 $recorder 2>/dev/null; do sleep 0.2; ticks=$((ticks + 1)); done
  kill -INT $recorder 2>/dev/null; wait $recorder 2>/dev/null
fi
text=$(REXKIT_LANGUAGE=$language "$listen" "$file") || exit 2
printf '=%s\n' "$(printf %s "$text" | tr '\n' ' ')"]]

-- Whether a phone, or another device, is ready to be the microphone of this computer.
local MICROPHONE = "com.superlogical.rex.microphone"
local function phone_talks()
  local sessions = rex.call("session.list", {})
  for _, session in ipairs(sessions and sessions.sessions or {}) do
    local listed = rex.call("session.list_blocks", { session_id = session.session_id })
    for _, block in ipairs(listed and listed.blocks or {}) do
      if block.flavor == "com.superlogical.audio.microphone" then
        local reply = rex.call("block.method", { session_id = session.session_id, block_id = block.block_id, method = "status", args = {} })
        local status = reply and (reply.result or reply) or {}
        if status.ready and type(status.source) == "table" and status.source.client_id then return true end
      end
    end
  end
  return false
end

-- Listens until the user stops talking, and calls `done(self, text, err)` with what they said. `options` can have
-- `language`, such as "en-US", `silence`, the seconds of it that end the turn (1.5), `timeout` (60), `from`, "phone" or
-- "computer", `file` in place of a microphone, and `progress(self, text)` for what it has so far. The first call for
-- `progress` has an empty text: now it listens. Returns the same as `kit.work`, with `stop()`, which ends the turn and
-- keeps what was said, and `from`. Not for `draw`.
function kit.listen(self, options, done)
  options = options or {}
  if os.getenv("REXKIT_TEST") then return wait_for_test(self, "listen", done, options) end
  local stop, limit = os.tmpname(), math.max(1, math.min(600, options.timeout or 60))
  os.remove(stop)
  local from = options.from or not WINDOWS and phone_talks() and "phone" or "computer"
  local command, env
  if WINDOWS then command = { "cmd", "/c", "echo listening doesn't work on Windows yet>&2 & exit 2" }
  elseif rex.fs.stat("/usr/bin/say") then
    local sum = 0
    for i = 1, #HEAR do sum = (sum * 31 + HEAR:byte(i)) % 4294967291 end
    command, env = { "/bin/sh", "-c", HEAR_MAC, "rexkit", ROOT .. "/rexkit/bin", string.format("hear-%08x", sum), "stop", stop, "timeout", tostring(limit) }, { REXKIT_HEAR = HEAR }
    local function add(name, value) if value then command[#command + 1], command[#command + 2] = name, tostring(value) end end
    add("language", options.language)
    add("silence", options.silence)
    add("file", options.file)
    add("device", from == "phone" and MICROPHONE)
  else
    command = { "/bin/sh", "-c", HEAR_LINUX, "rexkit", ROOT .. "/rexkit/listen", options.file or "", stop, tostring(math.ceil(limit)), options.language or "" }
  end
  local job = kit.work(self, {
    command = command, env = env, timeout = limit + 180,
    progress = function(block, text)
      local now
      for line in text:gmatch("[^\n]+") do now = line:match("^~(.*)$") or now end
      if now and options.progress then options.progress(block, now) end
    end,
  }, function(block, result)
    os.remove(stop)
    local text = ("\n" .. (result.text or "")):match("\n=([^\n]*)")
    if done then done(block, text and text ~= "" and text or nil, not text and (result.error or "it stopped") or text == "" and "nobody said anything" or nil) end
  end)
  job.from = from
  job.stop = function()
    local file = io.open(stop, "wb")
    if file then file:close() end
  end
  return job
end
end


-- What an agent's terminal shows now, as text.
function kit.screen(agent)
  local reply = rex.call("block.method", {
    session_id = agent.session_id,
    block_id = agent.block_id,
    method = "format",
    args = { format = "text", area = { from = { tag = "active", x = 0, y = 0 } } },
  })
  return reply and (reply.result or reply).content
end

-- Goes to an agent's terminal. Returns true, or nil and an error message.
function kit.go_to(agent)
  local reply, err = rex.call("session.focus_block", {
    session_id = agent.session_id, block_id = agent.block_id,
  })
  if reply then return true end
  return nil, err
end

-- Sends an agent a message, as if you had typed it. Returns true, or nil and an error message. It
-- refuses while the agent waits for an answer: enter could approve a command that nobody has read.
function kit.reply(agent, text)
  local at = { session_id = agent.session_id, block_id = agent.block_id }
  local status = rex.call("block.method", {
    session_id = at.session_id, block_id = at.block_id, method = "program_status", args = {},
  })
  local records = status and (status.result or status).records or {}
  if not records[1] then return nil, "the agent is gone" end
  for _, record in ipairs(records) do
    if record.state == "blocked" then return nil, "it waits for an answer in its own terminal" end
  end
  local reply, err = rex.call("block.method", {
    session_id = at.session_id, block_id = at.block_id, method = "input",
    args = { parts = { { paste = text }, { key = "enter" } } },
  })
  if reply then return true end
  return nil, err
end

-- Whether a block's file has a part that is typed in.
local function has_typing(source)
  local path = source:gsub("^@", "")
  local file = io.open(ROOT .. "/" .. path, "rb") or io.open(path, "rb")
  local text = file and file:read("*a") or ""
  if file then file:close() end
  return (text:find("ui%.textarea%f[^%w_]") or text:find("ui%.terminal%f[^%w_]")) ~= nil
end

-- Declares a block, like `rex.block_type`, with these fields too:
--   live     What feeds it: a table of sources, or a function(self) that returns one.
--   on_live  function(self, key, data), called with what they say.
--   accepts  What other blocks can send it: { [topic] = { title, run = function(self, data, from) } }
--            What `run` returns is the answer for a block that used `kit.ask`.
--   opens    File types that open in this block, such as { "text/csv", "image/*" }.
--   drops    What can be dropped on it, such as { "file", "directory", "text/plain" }.
--   on_open  function(self, items, at), called with both. `at` is the cell of a drop. `opens` and `drops`
--            need `kit.plugin` in init.lua, and work with one block in a plugin.
--   drags    function(self, at), called when the user drags from a cell. Returns the paths to drag, or nil.
--   ui       In place of `draw`: function(self, size), which returns parts, such as kit.ui.column{ ... }. The
--            block then has their mouse and keys too. `size` has `width` and `height` in points.
--   settings What the user can change: a list of { key, title, value, choices, min, max, step, unit, note }.
--            `kit.settings(self)` has them. They are on a page of their own, which `,` opens.
--   on_settings  function(self, settings), called after a change.
--   version, upgrade  The number of the format of `self.state`, and how to get there from the one before:
--            { [2] = function(state) ... return state end }. Data from before `version` was there has version 1.
--   types    true if the user types in a part, `ui.textarea` or `ui.terminal`: the block's own keys then wait until
--            they leave it. The kit sees this itself if the parts are in the same file.
--   requires_runtime  true if it's no use without the runtime. `rexkit` then installs that too.
function kit.block(spec)
  local block, methods = {}, {}
  for key, value in pairs(spec) do block[key] = value end
  for key, value in pairs(spec.methods or {}) do methods[key] = value end
  block.methods, block.live, block.on_live, block.accepts = methods, nil, nil, nil
  block.requires_runtime, block.opens, block.drops, block.on_open, block.drags = nil, nil, nil, nil, nil
  block.ui, block.settings, block.on_settings, block.version, block.upgrade, block.types = nil, nil, nil, nil, nil, nil
  local types, by_key = spec.types, {}
  if types == nil and spec.ui then types = has_typing(debug.getinfo(2, "S").source) end

  -- The timer runs while there is something to look after.
  local function begin(self)
    if not self.cache.rexkit_refresh then
      upgrade(self, spec)
      if spec.settings then self.cache.rexkit_settings = function() return read_settings(spec) end end
      local function look()
        if spec.live or next(self.cache.rexkit_work or {}) then
          self.cache.rexkit_timer = self.cache.rexkit_timer or self:every(1, look)
        elseif self.cache.rexkit_timer then
          self.cache.rexkit_timer:stop()
          self.cache.rexkit_timer = nil
        end
        keep_live(self, spec)
      end
      self.cache.rexkit_refresh = function() self:after(0, look) end
      if spec.live then self.cache.rexkit_refresh() end
    end
  end
  -- In both, because Rex doesn't call `create` for a block that it restores.
  block.create = function(self, ...)
    begin(self)
    if spec.create then spec.create(self, ...) end
    stamp(self, spec)
  end
  block.draw = (spec.draw or spec.ui) and function(self, frame)
    begin(self)
    if self.cache.rexkit_stuck then
      local y = 1
      for _, text in ipairs{ "This block can't read its saved data. The data is still there.", self.cache.rexkit_stuck } do
        for _, line in ipairs(rex.text.wrap(text, frame.width)) do frame:print(1, y, line) y = y + 1 end
      end
      return
    end
    stamp(self, spec)
    if self.cache.rexkit_missing and spec.requires_runtime then
      frame:print(1, 1, "This block needs the RexKit runtime.")
      frame:print(1, 2, "Install it with: rexkit runtime")
      return
    end
    if self.cache.rexkit_setting then return kit.show(self, frame, settings_page(spec)) end
    if spec.draw and not spec.ui then return spec.draw(self, frame) end
    local size = cell(self)
    return kit.show(self, frame, spec.ui(self, {
      width = frame.width * 8, height = frame.height * 8 * size.tall / size.wide, columns = frame.width, rows = frame.height,
    }))
  end
  if spec.ui or spec.settings then
    local on = {}
    for key, value in pairs(spec.on or {}) do on[key] = value end
    local mouse = on.mouse
    function on.mouse(self, event)
      if (spec.ui or self.cache.rexkit_setting) and kit.mouse(self, event) or self.cache.rexkit_setting then return end
      if mouse then return mouse(self, event) end
    end
    local paste = on.paste
    function on.paste(self, event)
      if (spec.ui or self.cache.rexkit_setting) and kit.paste(self, event) or self.cache.rexkit_setting then return end
      if paste then return paste(self, event) end
    end
    block.on = on
    function block.key(self, event)
      -- While something is typed, no key does anything else. Rex would give those of a method away first.
      if types then
        local state = ui_state(self)
        if (state.typing or state.pop) and kit.press(self, event) then return end
        local method = by_key[event.key]
        if method and (not self.cache.rexkit_setting or method == methods.settings) then
          method.run(self, {})
          return self:redraw()
        end
      end
      if self.cache.rexkit_setting and (event.key == "esc" or event.key == "escape") then
        self.cache.rexkit_setting = nil
        self:redraw()
      elseif (spec.ui or self.cache.rexkit_setting) and kit.press(self, event) or self.cache.rexkit_setting then
        return
      elseif spec.key then
        return spec.key(self, event)
      end
    end
  end
  if spec.ui then
    methods.block_text = methods.block_text or {
      description = "What the block shows, as text.",
      args = {},
      run = function(self) return { text = kit.text(self) } end,
    }
  end
  if spec.settings and not methods.settings then
    local taken
    for _, method in pairs(methods) do taken = taken or type(method) == "table" and describe(method.keys):find(":,", 1, true) end
    methods.settings = {
      title = "Settings…",
      description = "Show what can be changed in this block, or go back.",
      keys = not taken and "," or nil,
      run = function(self)
        self.cache.rexkit_setting = not self.cache.rexkit_setting or nil
        ui_state(self).scroll = 0
        self:redraw()
      end,
    }
  end
  if types then
    for name, method in pairs(methods) do
      if type(method) == "table" and method.keys then
        local mine = {}
        for key, value in pairs(method) do mine[key] = value end
        mine.keys, methods[name] = nil, mine
        for _, key in ipairs(type(method.keys) == "table" and method.keys or { method.keys }) do by_key[key] = mine end
      end
    end
  end
  if os.getenv("REXKIT_TEST") then
    methods.rexkit_answer = {
      description = "Answer a question of the block, in a test.",
      args = { text = "string" },
      run = function(self, args)
        local one = table.remove(self.cache.rexkit_asked or {}, 1)
        if not one then error("the block doesn't ask or listen now", 0) end
        local answer, items = args.text, one.question.items
        if one.done and answer == "" then one.done(self, nil, one.kind == "prompt" and "cancelled" or "nobody said anything")
        elseif one.done then
          for _, item in ipairs(items or {}) do if type(item) == "table" and item.title == answer then answer = item.id end end
          one.done(self, one.question.multiple and { answer } or answer)
        end
        self:redraw()
      end,
    }
    methods.rexkit_press = {
      description = "Press the part that says a text, in a test.",
      args = { text = "string" },
      run = function(self, args)
        for _, line in ipairs((self.cache.rexkit_ui or {}).lines or {}) do
          for _, place in ipairs(line[2]) do
            if place.run and (place.text or line[1]):find(args.text, 1, true) then return tell(self, place.run) end
          end
        end
        error("no part that can be pressed says " .. args.text, 0)
      end,
    }
    methods.rexkit_sample = {
      description = "Take a sample of live data, in a test.",
      args = { key = "string", data = "string" },
      run = function(self, args)
        if not spec.on_live then error("this block has no `on_live`", 0) end
        spec.on_live(self, args.key, rex.json.decode(args.data))
        self:redraw()
      end,
    }
  end
  block.events = {}
  for key, value in pairs(spec.events or {}) do block.events[key] = value end
  block.events.rexkit_write = { token = "string", text = "string" }
  block.events.rexkit_want = { token = "string", job = "string" }
  block.events.rexkit_stop = { token = "string" }
  methods.rexkit_live = {
    description = "RexKit's background work reports here.",
    args = { token = "string", data = "string", helper = "string?" },
    run = function(self, args)
      for key, live in pairs(self.cache.rexkit_live or {}) do
        if live.token == args.token then
          -- Only the first helper that takes the job keeps it.
          live.helper = live.helper or args.helper
          live.shared = (args.helper or ""):find("^runtime") ~= nil
          if live.helper ~= args.helper then return { stop = true } end
          live.seen = rex.time.monotonic()
          local data = rex.json.decode(args.data) or {}
          if data.ended then live.ended = live.seen end
          local work = (self.cache.rexkit_work or {})[key]
          if work and data.ended then
            local file = data.path and io.open(data.path, "rb")
            local text = file and file:read("*a") or ""
            if file then file:close() end
            finish_work(self, key, { text = text, code = data.ended, error = data.error })
          elseif work then
            if data.text and work.progress then work.progress(self, data.text) end
          elseif next(data) and spec.on_live then
            local from = live.from or { key = key }
            data.host = from.host
            spec.on_live(self, from.key, data)
          end
          return { stop = false }
        end
      end
      return { stop = true }
    end,
  }

  -- `kit.plugin` reads the descriptions.
  local function opener(title, list, output)
    return {
      description = title .. " (RexKit): " .. table.concat(list, ", ") .. "; from RexKit.",
      args = { items = "any?", index = "integer?", at = "any?" },
      run = function(self, args)
        local items, at = {}, args.at
        for i, item in ipairs(args.items or {}) do
          if item.path or item.data then items[#items + 1] = item end
          if args.index == i - 1 then items.index = #items end
        end
        if #items == 0 then error("this block only takes files from the computer that it runs on", 0) end
        items.index = items.index or 1
        -- From 1, as in the block's other events.
        at = at and { x = at.x + 1, y = at.y + 1 } or nil
        if spec.on_open(self, items, at) == false then return output end
        self:redraw()
        return {}
      end,
    }
  end
  if spec.opens then methods.open = opener("Rex opens", spec.opens, { declined = true }) end
  if spec.drops then methods.drop = opener("Rex drops", spec.drops, {}) end

  if spec.drags then
    -- A block that takes the mouse has no text selection, which would start in place of a drag.
    block.on = { mouse = function() end }
    for key, value in pairs(spec.on or {}) do block.on[key] = value end
    methods.drag = {
      description = "Rex drags (RexKit): file; from RexKit.",
      args = { at = "any?" },
      run = function(self, args)
        local at = args.at or { x = 0, y = 0 }
        local paths = spec.drags(self, { x = at.x + 1, y = at.y + 1 }) or {}
        if type(paths) == "string" then paths = { paths } end
        local items = {}
        for i, path in ipairs(paths) do
          local file = rex.fs.stat(path)
          if not file then error("can't drag " .. path .. ": it isn't there", 0) end
          items[i] = {
            kind = file.kind == "directory" and "directory" or "file", path = path,
            name = path:match("[^/\\]+$"), size = file.kind ~= "directory" and file.size or nil,
          }
        end
        return #items > 0 and { items = items } or {}
      end,
    }
  end

  if spec.accepts then
    methods.block_actions = {
      description = "List what other blocks can send to this one.",
      args = {},
      run = function()
        local actions = {}
        for topic, action in pairs(spec.accepts) do
          actions[#actions + 1] = { topic = topic, title = action.title }
        end
        table.sort(actions, function(a, b) return a.topic < b.topic end)
        return { actions = actions }
      end,
    }
    methods.block_message = {
      description = "Take a message from another block.",
      args = { topic = "string", data = "string", from = "string?" },
      run = function(self, args)
        local action = spec.accepts[args.topic]
        if not action then error("this block doesn't take " .. args.topic, 0) end
        local data = rex.json.decode(args.data)
        if data == nil or data == rex.json.null then data = {} end
        local answer = action.run(self, data, args.from)
        -- As text, because Lua has one empty table for both [] and {}.
        return { ok = true, answer = answer ~= nil and rex.json.encode(answer) or nil }
      end,
    }
  end
  if spec.version then
    -- Nothing may change data that this version can't read.
    local function guard(run)
      return function(self, ...)
        begin(self)
        if self.cache.rexkit_stuck then return end
        return run(self, ...)
      end
    end
    block.key = block.key and guard(block.key)
    local on = {}
    for key, value in pairs(block.on or {}) do on[key] = guard(value) end
    block.on = block.on and on
    for key, method in pairs(methods) do
      if type(method) == "table" and method.run then
        local mine = {}
        for name, value in pairs(method) do mine[name] = value end
        mine.run = guard(method.run)
        methods[key] = mine
      end
    end
  end
  rex.block_type(block)
end

return kit
