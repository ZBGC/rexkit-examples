-- Shows what a program prints, as it prints it: a log, a build, or a chat server.
--   rex block new local.feed.block '{"command":["tail","-f","/tmp/app.log"]}'
-- Add "every":30 to run it again and again, and show only its latest answer.

local kit = require("block_feed.rexkit")
local style = rex.tui.style
local dim, amber, red = style{ dim = true }, style{ fg = "#e0a050" }, style{ fg = "#e0605a" }
local selected = style{ bold = true, reverse = true }
local MOST = 2000

-- The lines that match the filter.
local function shown(self)
  local filter = (self.state or {}).filter or ""
  if filter == "" then return self.cache.lines or {} end
  local found = {}
  for _, line in ipairs(self.cache.lines or {}) do
    if line:lower():find(filter:lower(), 1, true) then found[#found + 1] = line end
  end
  return found
end

local function command(self)
  return type((self.options or {}).command) == "table" and self.options.command or nil
end

-- Moves the selection. At the end, it follows new lines again.
local function move(self, by)
  local count = #shown(self)
  local at = math.max(1, math.min(count, (self.cache.at or count) + by))
  self.cache.at = at < count and at or nil
end

-- Offers the selected line to the blocks that take one.
local function share(self)
  local lines = shown(self)
  local line = lines[self.cache.at or #lines]
  if not line then return end
  local receivers = kit.receivers(self, "selection")
  if #receivers == 0 then
    self.cache.note = "No open block takes a line"
  elseif #receivers == 1 then
    local ok, err = kit.send(self, receivers[1], { text = line })
    self.cache.note = ok and receivers[1].title .. ": sent" or tostring(err)
  else
    self.cache.choice = { receivers = receivers, line = line, at = 1 }
  end
end

local function choose(self, key)
  local choice = self.cache.choice
  if key == "up" then choice.at = math.max(1, choice.at - 1)
  elseif key == "down" then choice.at = math.min(#choice.receivers, choice.at + 1)
  else
    self.cache.choice = nil
    if key == "enter" then
      local to = choice.receivers[choice.at]
      local ok, err = kit.send(self, to, { text = choice.line })
      self.cache.note = ok and to.title .. ": sent" or tostring(err)
    end
  end
end

kit.block{
  name = "local.feed.block",
  title = "Feed",
  description = "Shows what a program prints, as it prints it.",

  live = function(self)
    if not command(self) then return {} end
    return { feed = { command = command(self), cwd = self.options.cwd, every = self.options.every } }
  end,
  on_live = function(self, _, data)
    local lines = self.cache.lines or {}
    -- `every` gives the whole answer each time, and a program that starts again starts over.
    if data.code or (data.text and self.cache.over) then lines = {} end
    self.cache.over = data.ended ~= nil
    for line in (data.text or ""):gmatch("([^\r\n]*)\r?\n?") do
      if line ~= "" then lines[#lines + 1] = line:gsub("\27%[[%d;]*%a", ""):gsub("%c", " ") end
    end
    if #lines > MOST then
      local kept = {}
      for i = #lines - MOST + 1, #lines do kept[#kept + 1] = lines[i] end
      lines = kept
    end
    self.cache.lines = lines
    self.cache.problem = data.error or (data.ended and "it ended with code " .. data.ended) or nil
  end,

  accepts = {
    ["selection.get"] = {
      title = "The selected line",
      run = function(self)
        local lines = shown(self)
        local line = lines[self.cache.at or #lines]
        return line and { text = line, directory = self.options.cwd }
      end,
    },
  },

  draw = function(self, frame)
    local head, body = frame:cut_top(1)
    local foot
    body, foot = body:cut_bottom(1)
    local lines, state = shown(self), self.state or {}
    head:print(1, 1, table.concat(command(self) or { "Feed" }, " "))
    head:print_right(1, dim(#lines .. " lines"))
    if self.cache.choice then
      local choice = self.cache.choice
      body:list{
        items = choice.receivers,
        selected = choice.at,
        row = function(to) return { to.title, dim(to.label or "") } end,
        columns = { {}, {} },
      }
      return foot:hints{ { key = "enter", label = "send" }, { key = "esc", label = "back" } }
    end
    if #lines == 0 then
      local text = command(self) and "Nothing yet" or 'Open it with options: {"command":["tail","-f","FILE"]}'
      body:print(1, 2, self.cache.problem and red(self.cache.problem) or dim(text))
    end
    self.cache.list = body:list{ items = lines, selected = self.cache.at or #lines, last = self.cache.list }
    if self.cache.note then foot:print(1, 1, amber(self.cache.note))
    elseif self.cache.problem then foot:print(1, 1, red(self.cache.problem))
    elseif state.filter then foot:print(1, 1, amber("only " .. state.filter), dim("  esc shows all"))
    else
      foot:hints{ { key = "/", label = "filter" }, { key = "enter", label = "send line" }, { key = "end", label = "follow" } }
    end
  end,

  key = function(self, event)
    self.cache.note = nil
    if self.cache.choice then return choose(self, event.key) end
    if event.key == "up" then move(self, -1)
    elseif event.key == "down" then move(self, 1)
    elseif event.key == "end" then self.cache.at = nil
    elseif event.key == "enter" then share(self)
    elseif event.key == "esc" then self.state = {}
    end
  end,
  on = {
    mouse = function(self, event)
      if event.kind == "wheel" then move(self, (event.dy or 0) * 3) end
    end,
  },
  methods = {
    filter = {
      title = "Filter",
      description = "Show only the lines with some text.",
      keys = "/",
      run = function(self)
        local text = self:input{ title = "Only lines with: ", text = (self.state or {}).filter or "" }
        if text then self.state = { filter = text ~= "" and text or nil } end
      end,
    },
  },
}
