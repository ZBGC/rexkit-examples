-- Every coding agent that is open in Rex, with those that need you first. Look at one, answer it, or go
-- to it. It knows any program that reports its status to Rex.
--   rex block new local.agents.block

local kit = require("block_agents.rexkit")
local style = rex.tui.style
local dim, bold = style{ dim = true }, style{ bold = true }
local STATES = {
  blocked = { "●", style{ fg = "#e0a050" }, "needs you" },
  error = { "●", style{ fg = "#e0605a" }, "failed" },
  working = { "●", style{ fg = "#5a9ae0" }, "working" },
  done = { "●", style{ fg = "#6fc28b" }, "done" },
  idle = { "○", dim, "idle" },
}
local NAMES = { ["claude-code"] = "Claude", codex = "Codex", antigravity = "Antigravity" }

local function selected(self)
  local agents = self.cache.agents or {}
  for at, agent in ipairs(agents) do
    if agent.block_id == self.cache.chosen then return agent, at end
  end
  return agents[1], 1
end

local function ago(since)
  local seconds = math.max(0, rex.time.now() - since)
  if seconds < 60 then return "now" end
  if seconds < 3600 then return math.floor(seconds / 60) .. "m" end
  return math.floor(seconds / 3600) .. "h"
end

local function folder(agent)
  return (agent.directory or ""):match("([^/\\]+)[/\\]*$") or agent.label or ""
end

-- The last lines of the selected agent's terminal.
local function peek(self)
  local agent = selected(self)
  local lines = {}
  for line in ((agent and kit.screen(agent) or "") .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("%s+$", "")
    if line ~= "" then lines[#lines + 1] = line end
  end
  self.cache.screen = lines
  self:redraw()
end

local function choose(self, at)
  local agents = self.cache.agents or {}
  local agent = agents[math.max(1, math.min(#agents, at))]
  if not agent then return end
  self.cache.chosen, self.cache.note = agent.block_id, nil
  peek(self)
end

local function go(self)
  local agent = selected(self)
  if not agent then return end
  local ok, err = kit.go_to(agent)
  self.cache.note = not ok and tostring(err) or nil
end

kit.block{
  name = "local.agents.block",
  title = "Agents",
  description = "Every coding agent that is open, with those that need you first.",
  requires_runtime = true,

  live = { agents = { agents = true } },
  on_live = function(self, _, data)
    if data.error then self.cache.note = data.error end
    if not data.agents then return end
    -- The selection stays with its agent, also when the order changes.
    local agent = selected(self)
    self.cache.agents = data.agents
    self.cache.chosen = agent and agent.block_id
    peek(self)
  end,

  draw = function(self, frame)
    -- Not in `create`, which Rex doesn't call for a block that it restores.
    self.cache.timer = self.cache.timer or self:every(2, function() peek(self) end)
    local agents = self.cache.agents
    local agent, at = selected(self)
    local head, body = frame:cut_top(1)
    local foot
    body, foot = body:cut_bottom(1)
    local waiting = 0
    for _, one in ipairs(agents or {}) do
      if one.state == "blocked" then waiting = waiting + 1 end
    end
    head:print(1, 1, bold("Agents"))
    head:print_right(1, waiting > 0 and STATES.blocked[2](waiting .. " need" .. (waiting == 1 and "s" or "") .. " you")
      or dim(#(agents or {}) .. " open"))
    if not agent then
      body:print(1, 2, dim(agents and "No agent is open" or "Looking…"))
      return
    end
    local list, screen = body:cut_top(math.min(#agents, math.max(3, math.floor(body.height / 2))))
    self.cache.list = list:list{
      items = agents,
      selected = at,
      last = self.cache.list,
      columns = { { width = 1 }, {}, {}, {}, { align = "right" } },
      row = function(one)
        local state = STATES[one.state] or STATES.idle
        return {
          state[2](state[1]),
          NAMES[one.app] or one.app or "Program",
          folder(one),
          dim(one.message or state[3]),
          dim(ago(one.since)),
        }
      end,
    }
    if screen.height > 1 then
      screen:print(1, 1, dim(string.rep("─", screen.width)))
      local lines = self.cache.screen or {}
      local room = screen.height - 1
      for row = 1, math.min(room, #lines) do
        screen:print(1, row + 1, dim(rex.text.truncate(lines[math.max(0, #lines - room) + row], screen.width)))
      end
    end
    if self.cache.note then foot:print(1, 1, STATES.blocked[2](self.cache.note))
    else foot:hints{ { key = "enter", label = "go to" }, { key = "r", label = "reply" }, { key = "↑↓", label = "select" } } end
  end,

  key = function(self, event)
    local _, at = selected(self)
    if event.key == "up" then choose(self, at - 1)
    elseif event.key == "down" then choose(self, at + 1)
    elseif event.key == "enter" then go(self) end
  end,
  methods = {
    reply = {
      title = "Reply",
      description = "Answer the selected agent.",
      keys = "r",
      run = function(self)
        local agent = selected(self)
        if not agent then return end
        if agent.state == "blocked" then
          self.cache.note = "It waits for an answer. Press enter to go there"
          return
        end
        local text = self:input{ title = "Reply to " .. folder(agent) .. ": ", text = "" }
        if not text or text == "" then return end
        local ok, err = kit.reply(agent, text)
        self.cache.note = ok and "Sent" or tostring(err)
        self:after(3, function()
          if self.cache.note == "Sent" then self.cache.note = nil end
          self:redraw()
        end)
      end,
    },
  },
}
