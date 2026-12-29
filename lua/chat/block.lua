-- A chat with Claude that looks like Messages: the system's own font, bubbles, and buttons to click. It shows
-- `kit.canvas` with text that flows. For macOS. It needs Claude Code, which answers with your account.
--   rex block new local.chat.block '{"dir":"~/Developer/mine"}'
-- Claude can read files, first of all those in that folder, and search the web. It can't change anything.
-- Options: `dir`, `model` ("opus", "sonnet" or "haiku"), `theme` ("light" or "dark"), and `background`, the
-- whole path of a picture to have behind the bubbles. It plays a sound when an answer is there, unless `sound`
-- is false.

---@type rexkit
local kit = require("block_chat.rexkit")

local THEMES = {
  light = { paper = "#ffffff", ink = "#000000", soft = "#8a8a8e", line = "#d9d9de", bar = "#f8f8fa", bubble = "#e9e9eb", code = "#ffffff", blue = "#0a7aff", red = "#d70015" },
  dark = { paper = "#000000", ink = "#ffffff", soft = "#8d8d93", line = "#2f2f33", bar = "#161618", bubble = "#26262a", code = "#111113", blue = "#0a84ff", red = "#ff6961" },
}
local MODELS = { "sonnet", "opus", "haiku" }
local IDEAS = { "What can you help me with?", "What's in this folder?", "Explain Rex blocks simply" }
local SIZE, LEADING = 15, 22
local ASK = [[
printf '%s' "$1" | exec claude -p --model "$2" --output-format stream-json --include-partial-messages --verbose \
  --strict-mcp-config --tools "Read,Glob,Grep,WebSearch" --allowedTools "Read,Glob,Grep,WebSearch" ${3:+--resume "$3"}]]

local function saved(self) return self.state or {} end
local function save(self, changes)
  local state = {}
  for key, value in pairs(saved(self)) do state[key] = value end
  for key, value in pairs(changes) do state[key] = value end
  self.state = state
end
local function model(self) return saved(self).model or self.options.model or MODELS[1] end
local function folder(self) return ((self.options.dir or "~"):gsub("^~", rex.fs.home_dir())) end

local function add(self, message)
  local messages = {}
  for i, one in ipairs(saved(self).messages or {}) do messages[i] = one end
  message.time = message.time or os.time()
  messages[#messages + 1] = message
  while #messages > 200 do table.remove(messages, 1) end
  save(self, { messages = messages })
end

local function finish(self, problem)
  local now = self.cache.answer
  self.cache.answer, self.cache.job = nil, nil
  if now and now.text ~= "" then add(self, { from = "claude", text = now.text }) end
  if problem then add(self, { from = "problem", text = problem }) end
  self:redraw()
end

local DOING = { Read = "Reading", Glob = "Looking for files", Grep = "Searching files", WebSearch = "Searching the web" }
local function hear(self, text)
  local answer = self.cache.answer
  if not answer then return end
  for line in text:gmatch("[^\n]+") do
    local ok, data = pcall(rex.json.decode, line)
    data = ok and type(data) == "table" and data or {}
    if data.type == "stream_event" then
      local event = data.event or {}
      local delta, part = event.delta or {}, event.content_block or {}
      if delta.type == "text_delta" then
        answer.text, answer.doing = answer.text .. delta.text, nil
      elseif event.type == "content_block_start" and part.type == "tool_use" then
        answer.doing = DOING[part.name] or part.name
        if answer.text ~= "" and not answer.text:find("\n\n$") then answer.text = answer.text .. "\n\n" end
      end
    elseif data.type == "result" then
      answer.session = data.session_id
      if data.is_error then answer.problem = tostring(data.result or "Claude couldn't answer") end
    end
  end
  self:redraw()
end

-- Three dots that move until the first words are there.
local function tick(self)
  self.cache.ticking = nil
  if not self.cache.answer then return end
  self.cache.dots = ((self.cache.dots or 0) + 1) % 3
  self.cache.ticking = self:after(0.35, tick)
  self:redraw()
end

local function send(self, text)
  text = text or self.cache.draft or ""
  if self.cache.answer or not text:find("%S") then return end
  add(self, { from = "me", text = text })
  self.cache.draft, self.cache.at, self.cache.scroll = "", 0, 0
  self.cache.answer = { text = "" }
  tick(self)
  self.cache.job = kit.work(self, {
    command = { "/bin/zsh", "-lc", ASK, "chat", text, model(self), saved(self).session or "" },
    cwd = folder(self), timeout = 600, progress = hear,
  }, function(_, result)
    local answer = self.cache.answer or {}
    if answer.session then save(self, { session = answer.session }) end
    local problem = answer.problem or not answer.session and (result.error or "Claude didn't answer") or nil
    finish(self, problem)
    kit.sound(self, problem and "error" or "done")
  end)
end

local function stop(self)
  if not self.cache.job then return end
  self.cache.job.cancel()
  finish(self)
end
local function fresh(self)
  stop(self)
  save(self, { messages = {}, session = false })
  self.state = { model = saved(self).model }
  self.cache.scroll = 0
end
local function next_model(self)
  for i, name in ipairs(MODELS) do
    if name == model(self) then save(self, { model = MODELS[i % #MODELS + 1] }) return end
  end
  save(self, { model = MODELS[1] })
end

---------------------------------------------------------------------------------------------------
-- Text that flows. A line is a list of runs, each with its own font.

local function runs(text, base)
  local list = {}
  local function put(part, more)
    if part == "" then return end
    local o = {}
    for key, value in pairs(base) do o[key] = value end
    for key, value in pairs(more or {}) do o[key] = value end
    list[#list + 1] = { text = part, o = o }
  end
  while text ~= "" do
    local a, b, bold = text:find("%*%*(.-)%*%*")
    local c, d, code = text:find("`([^`]+)`")
    local e, f, slanted = text:find("%*([^%s*][^*]-)%*")
    if e and (a and e >= a or c and e > c) then e = nil end
    if e then
      put(text:sub(1, e - 1))
      put(slanted, { italic = true })
      text = text:sub(f + 1)
    elseif c and (not a or c < a) then
      put(text:sub(1, c - 1))
      put(code, { font = "Menlo", size = base.size - 2 })
      text = text:sub(d + 1)
    elseif a then
      put(text:sub(1, a - 1))
      put(bold, { weight = 600 })
      text = text:sub(b + 1)
    else
      put(text)
      text = ""
    end
  end
  return list
end

-- Breaks the runs into lines, and adds them to `lines`.
local function flow(page, lines, list, width, indent, mark)
  local line = { x = indent, mark = mark, height = LEADING }
  local x = 0
  local function turn() lines[#lines + 1], line, x = line, { x = indent, height = LEADING }, 0 end
  local function put(word, o, wide)
    local last = line[#line]
    if last and last.o == o then last.text = last.text .. word
    else line[#line + 1] = { x = x, text = word, o = o } end
    x = x + wide
  end
  for _, run in ipairs(list) do
    for gap, word in run.text:gmatch("(%s*)(%S*)") do
      if gap ~= "" and x > 0 then put(" ", run.o, page:measure(" ", run.o)) end
      if word ~= "" then
        local wide = page:measure(word, run.o)
        if x > 0 and x + wide > width - indent then turn() end
        while wide > width - indent and #word > 1 do
          -- A word that is longer than a line, such as an address.
          local cut = math.max(1, math.floor(#word * (width - indent) / wide) - 1)
          while cut < #word and word:byte(cut + 1) >= 128 and word:byte(cut + 1) < 192 do cut = cut + 1 end
          put(word:sub(1, cut), run.o, 0)
          turn()
          word = word:sub(cut + 1)
          wide = page:measure(word, run.o)
        end
        put(word, run.o, wide)
      end
    end
  end
  lines[#lines + 1] = line
end

local function lay_out(page, text, width, color, plain)
  local lines, code = {}, false
  local base = { size = SIZE, fill = color }
  for row in (text .. "\n"):gmatch("(.-)\n") do
    if not plain and row:find("^%s*```") then
      code = not code
      lines[#lines + 1] = { x = 0, height = 8 }
    elseif code then
      -- Cut where the bubble ends, between letters. Each is as wide as the others.
      local rest, most = row:gsub("\t", "  "), math.max(8, math.floor((width - 24) / 7.53))
      repeat
        local at = math.min(#rest, most)
        while at > 1 and at < #rest and rest:byte(at + 1) >= 128 and rest:byte(at + 1) < 192 do at = at - 1 end
        lines[#lines + 1] = { x = 12, height = 19, code = true, { x = 0, text = rest:sub(1, at), o = { font = "Menlo", size = 12.5, fill = color } } }
        rest = rest:sub(at + 1)
      until rest == ""
    elseif not row:find("%S") then
      if #lines > 0 then lines[#lines + 1] = { x = 0, height = 10 } end
    elseif plain then flow(page, lines, { { text = row, o = base } }, width, 0)
    else
      local quote = row:match("^%s*>%s?(.*)")
      local title = row:match("^#+%s+(.*)")
      local bullet = row:match("^%s*[-*]%s+(.*)")
      local number, rest = row:match("^%s*(%d+[.)])%s+(.*)")
      if quote then
        local from = #lines + 1
        flow(page, lines, runs(quote, { size = SIZE, italic = true, fill = color }), width, 18)
        for i = from, #lines do lines[i].quote = true end
      elseif title then flow(page, lines, runs(title, { size = 17, weight = 700, fill = color }), width, 0)
      elseif bullet then flow(page, lines, runs(bullet, base), width, 18, "•")
      elseif number then flow(page, lines, runs(rest, base), width, 24, number)
      else flow(page, lines, runs(row, base), width, 0) end
    end
  end
  while #lines > 1 and #lines[#lines] == 0 and not lines[#lines].code do table.remove(lines) end
  if #lines > 0 and lines[#lines].code then lines[#lines + 1] = { x = 0, height = 6 } end
  local height, wide = 0, 0
  for _, line in ipairs(lines) do
    height = height + line.height
    local last = line[#line]
    if last then wide = math.max(wide, line.x + last.x + page:measure(last.text, last.o)) end
  end
  return { lines = lines, height = height, width = wide }
end

-- The same again for a message that hasn't changed.
local function laid_out(self, page, message, width, color, plain)
  local all = self.cache.layouts or {}
  self.cache.layouts = all
  local key = table.concat({ width, color, tostring(plain), message.text }, "\1")
  local found = all[message.from] and all[message.from][key]
  if found then return found end
  local before = page.unready
  page.unready = false
  local layout = lay_out(page, message.text, width, color, plain)
  if not page.unready and message ~= self.cache.answer then
    all[message.from] = all[message.from] or {}
    all[message.from][key] = layout
  end
  page.unready = page.unready or before
  return layout
end

local function draw_text(page, layout, x, y, theme, width)
  local from
  for i, line in ipairs(layout.lines) do
    if line.code and not from then
      from = y
      local tall = 0
      for j = i, #layout.lines do if not layout.lines[j].code then break end tall = tall + layout.lines[j].height end
      page:rect(x, y - 6, width, tall + 12, { fill = theme.code, radius = 10 })
    elseif not line.code then from = nil end
    if y > -30 and y < page.height + 30 then
      if line.quote then page:rect(x + 2, y, 3, line.height, { fill = theme.blue }) end
      if line.mark then page:text(x + (line.mark == "•" and 4 or 0), y + 16, line.mark, { size = SIZE, fill = theme.soft }) end
      for _, run in ipairs(line) do page:text(x + line.x + run.x, y + (line.code and 13 or 16), run.text, run.o) end
    end
    y = y + line.height
  end
end

---------------------------------------------------------------------------------------------------

-- Without a picture behind it, the chat has no color of its own. It then has that of Rex, like the space around it.
local function draw_header(self, page, theme)
  local middle, name = page.width / 2, model(self):gsub("^%l", string.upper)
  if self.options.background then page:rect(0, 0, page.width, page.height, { fill = theme.bar }) end
  page:svg(string.format('<defs><linearGradient id="face" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#e59a78"/>'
    .. '<stop offset="1" stop-color="#c8623c"/></linearGradient></defs><circle cx="%g" cy="24" r="18" fill="url(#face)"/>', middle))
  page:text(middle, 31, "C", { size = 20, weight = 600, fill = "#ffffff", align = "center" })
  page:text(middle, 56, "Claude", { size = 12, weight = 500, fill = theme.ink, align = "center" })
  local label = { size = 15, fill = theme.blue }
  page:text(20, 37, name, label)
  page:button(8, 12, page:measure(name, label) + 24, 40, next_model)
  page:text(page.width - 20, 37, "New Chat", { size = 15, fill = theme.blue, align = "right" })
  page:button(page.width - 100, 12, 100, 40, fresh)
  if self.options.background then page:rect(0, page.height - 1, page.width, 1, { fill = theme.line }) end
end

-- A bubble with a tail at its lower corner, as in Messages.
local function bubble(page, x, y, wide, tall, fill, mine)
  page:rect(x, y, wide, tall, { fill = fill, radius = 18 })
  local corner, way, low = mine and x + wide or x, mine and 1 or -1, y + tall
  page:svg(string.format('<path d="M%g %g C%g %g %g %g %g %g C%g %g %g %g %g %g Z" fill="%s"/>',
    corner, low - 17, corner, low - 7, corner + way * 2, low - 2, corner + way * 6, low,
    corner - way * 1, low + 0.6, corner - way * 7, low - 1, corner - way * 11, low - 5, fill))
end

local function draw_messages(self, page, theme)
  local column = math.min(page.width - 40, 720)
  local left = (page.width - column) / 2
  local messages = saved(self).messages or {}
  if #messages == 0 and not self.cache.answer then
    local middle = page.height / 2 - 50
    page:text(page.width / 2, middle, "How can I help?", { size = 28, weight = 700, fill = theme.ink, align = "center" })
    for i, idea in ipairs(IDEAS) do
      local o = { size = 14, weight = 500, fill = theme.ink, align = "center" }
      local wide, y = page:measure(idea, o) + 36, middle + 28 + (i - 1) * 46
      if y + 36 < page.height then
        page:rect(page.width / 2 - wide / 2, y, wide, 36, { fill = theme.bubble, radius = 18 })
        page:text(page.width / 2, y + 23, idea, o)
        page:button(page.width / 2 - wide / 2, y, wide, 36, function(self) send(self, idea) end)
      end
    end
    return
  end

  local items, total = {}, 24
  local function item(message)
    local mine = message.from == "me"
    local width = math.floor(column * (mine and 0.75 or 0.85)) - 28
    local layout = laid_out(self, page, message, width, mine and "#ffffff" or message.from == "problem" and theme.red or theme.ink, mine)
    local before = items[#items]
    -- Code fills its bubble.
    for _, line in ipairs(layout.lines) do if line.code then layout.width = width end end
    items[#items + 1] = { mine = mine, layout = layout, height = layout.height + 15, time = message.time, gap = before and 12 or 0 }
    if message.time and (not before or not before.time or message.time - before.time > 900) then items[#items].stamp, total = true, total + 28 end
    total = total + layout.height + 15 + items[#items].gap
  end
  for _, message in ipairs(messages) do item(message) end
  local answer = self.cache.answer
  if answer then
    if answer.text ~= "" then
      answer.from = "claude"
      item(answer)
    end
    total = total + 48
  end

  self.cache.most = math.max(0, total - page.height)
  self.cache.scroll = math.max(0, math.min(self.cache.scroll or 0, self.cache.most))
  local y = 24 + math.min(0, page.height - total) + self.cache.scroll
  for i, one in ipairs(items) do
    y = y + one.gap
    if one.stamp then
      local today = os.date("%Y%m%d", one.time) == os.date("%Y%m%d")
      local clock = os.date("%I:%M %p", one.time):gsub("^0", "")
      page:text(page.width / 2, y + 12, (today and "Today " or os.date("%b %d at ", one.time)) .. clock, { size = 11, weight = 500, fill = theme.soft, align = "center" })
      y = y + 28
    end
    if y + one.height > 0 and y < page.height then
      local wide = math.max(one.layout.width, 12) + 28
      local x = one.mine and left + column - wide or left
      bubble(page, x, y, wide, one.height, one.mine and theme.blue or theme.bubble, one.mine)
      draw_text(page, one.layout, x + 14, y + 7, theme, wide - 28)
    end
    y = y + one.height
    if one.mine and i == #items then page:text(left + column, y + 15, "Delivered", { size = 11, weight = 500, fill = theme.soft, align = "right" }) end
  end
  if answer then
    y = y + 12
    bubble(page, left, y, 58, 34, theme.bubble, false)
    for i = 0, 2 do page:circle(left + 17 + i * 12, y + 17, 4, { fill = theme.soft, opacity = i == self.cache.dots and 1 or 0.4 }) end
    if answer.doing then page:text(left + 70, y + 22, answer.doing .. "…", { size = 13, fill = theme.soft }) end
  end
  if self.cache.scroll > 40 then
    local x, down = page.width / 2, page.height - 26
    page:circle(x, down, 16, { fill = theme.bubble, stroke = theme.line, stroke_width = 1 })
    page:svg(string.format('<path d="M%g %g l5 5 l5 -5 M%g %g v-11" fill="none" stroke="%s" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>',
      x - 5, down + 1, x, down + 6, theme.ink))
    page:button(x - 20, down - 20, 40, 40, function(self) self.cache.scroll = 0 end)
  end
end

-- The lines of what is being typed, with the cursor in its place.
local MARK = "\226\128\139" -- a space without width
local function draft_lines(self, page, width)
  local text, at = self.cache.draft or "", self.cache.at or 0
  local layout = lay_out(page, text:sub(1, at) .. MARK .. text:sub(at + 1), width, "", true)
  return layout.lines
end

local function draw_composer(self, page, theme, lines)
  local column = math.min(page.width - 40, 720)
  local left, tall = (page.width - column) / 2, page.height - 18
  page:rect(left, 4, column, tall, { fill = self.options.background and theme.paper, stroke = theme.line, stroke_width = 1.2, radius = math.min(20, tall / 2) })
  local top = 4 + tall / 2 - #lines * LEADING / 2
  if (self.cache.draft or "") == "" then
    page:text(left + 20, top + 16, "Message Claude", { size = SIZE, fill = theme.soft })
  end
  for i, line in ipairs(lines) do
    local x, y = left + 18, top + (i - 1) * LEADING
    for _, run in ipairs(line) do
      local before, after = run.text:match("^(.-)" .. MARK .. "(.*)$")
      local o = { size = SIZE, fill = theme.ink }
      if before then
        local wide = page:measure(before, o)
        page:text(x + run.x, y + 16, before, o)
        if self.cache.focused ~= false then page:rect(x + run.x + wide - 0.5, y + 2, 2, 18, { fill = theme.blue, radius = 1 }) end
        page:text(x + run.x + wide, y + 16, after, o)
      else page:text(x + run.x, y + 16, run.text, o) end
    end
  end
  local x, y, busy = left + column - 22, 4 + tall - 22, self.cache.answer ~= nil
  local ready = busy or (self.cache.draft or ""):find("%S")
  page:circle(x, y, 15, { fill = ready and theme.blue or theme.line })
  if busy then page:rect(x - 5, y - 5, 10, 10, { fill = "#ffffff", radius = 2 })
  else
    page:svg(string.format('<path d="M%g %g v-12 M%g %g l5.5 -5.5 l5.5 5.5" fill="none" stroke="#ffffff" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/>',
      x, y + 6, x - 5.5, y - 0.5))
  end
  page:button(x - 22, y - 22, 44, 44, function(self) if self.cache.answer then stop(self) else send(self) end end)
end

local function insert(self, text)
  local draft, at = self.cache.draft or "", self.cache.at or 0
  text = text:gsub("\r\n?", "\n"):gsub("[%z\1-\8\11-\31\127]", "")
  self.cache.draft, self.cache.at = draft:sub(1, at) .. text .. draft:sub(at + 1), at + #text
end
-- The start of the letter before or after `at`, which can have several bytes.
local function letter(draft, at, way)
  repeat at = at + way until at <= 0 or at >= #draft or (draft:byte(at + 1) or 0) < 128 or draft:byte(at + 1) >= 192
  return math.max(0, math.min(#draft, at))
end

local KEYS = {
  enter = function(self) send(self) end,
  ["shift+enter"] = function(self) insert(self, "\n") end,
  ["alt+enter"] = function(self) insert(self, "\n") end,
  ["ctrl+j"] = function(self) insert(self, "\n") end,
  esc = stop,
  ["ctrl+n"] = fresh,
  ["ctrl+o"] = next_model,
  left = function(self) self.cache.at = letter(self.cache.draft or "", self.cache.at or 0, -1) end,
  right = function(self) self.cache.at = letter(self.cache.draft or "", self.cache.at or 0, 1) end,
  home = function(self) self.cache.at = 0 end,
  ["end"] = function(self) self.cache.at = #(self.cache.draft or "") end,
  backspace = function(self)
    local draft, at = self.cache.draft or "", self.cache.at or 0
    if at == 0 then return end
    local from = letter(draft, at, -1)
    self.cache.draft, self.cache.at = draft:sub(1, from) .. draft:sub(at + 1), from
  end,
  ["ctrl+u"] = function(self) self.cache.draft, self.cache.at = "", 0 end,
  up = function(self) self.cache.scroll = (self.cache.scroll or 0) + 60 end,
  down = function(self) self.cache.scroll = (self.cache.scroll or 0) - 60 end,
  pageup = function(self) self.cache.scroll = (self.cache.scroll or 0) + 400 end,
  pagedown = function(self) self.cache.scroll = (self.cache.scroll or 0) - 400 end,
}
KEYS["ctrl+a"], KEYS["ctrl+e"] = KEYS.home, KEYS["end"]

local function look(self)
  local found = rex.exec({ "/usr/bin/defaults", "read", "-g", "AppleInterfaceStyle" }, { timeout = 3 })
  local theme = found and found.code == 0 and found.stdout:find("Dark") and "dark" or "light"
  if theme ~= self.cache.theme then self.cache.theme = theme self:redraw() end
end

kit.block{
  name = "local.chat.block",
  title = "Chat",
  description = "Chat with Claude in a window that looks like an app.",
  methods = {
    -- The canvas is a picture, so this is how scripts and agents read the chat.
    messages = {
      description = "The messages in this chat.",
      args = {},
      run = function(self) return { messages = saved(self).messages or {}, answering = self.cache.answer ~= nil } end,
    },
    send = {
      description = "Send a message to Claude.",
      args = { text = "string" },
      run = function(self, args) send(self, args.text) return {} end,
    },
  },
  on = {
    mouse = function(self, event)
      if event.kind == "wheel" then self.cache.scroll = (self.cache.scroll or 0) - (event.dy or 0) * 22
      else kit.click(self, event) end
    end,
    paste = function(self, event) insert(self, event.text) end,
    focus = function(self, event) self.cache.focused = event.focused end,
  },
  key = function(self, event)
    local run = KEYS[event.key]
    if run then run(self)
    elseif event.text and event.text ~= "" and not event.key:find("^ctrl%+") then insert(self, event.text)
    elseif event.key == "space" then insert(self, " ") end
  end,
  draw = function(self, frame)
    if not self.cache.looking then
      self.cache.looking = true
      self:after(0, look)
      self:every(20, look)
    end
    local theme = THEMES[self.options.theme or self.cache.theme or "light"] or THEMES.light
    local picture = self.options.background
    if picture then kit.background(self, frame, (picture:gsub("^~", rex.fs.home_dir()))) end
    local composer = kit.canvas(self, frame, { name = "composer" })
    local column = math.min(composer.width - 40, 720)
    local lines = draft_lines(self, composer, column - 70)
    while #lines > 8 do table.remove(lines, 1) end
    local tall = math.ceil((#lines * LEADING + 22 + 18) * composer.rows / composer.height)
    if frame.height < tall + 8 then frame:print(1, 1, "Make this pane taller") return end

    local header = kit.canvas(self, frame, { name = "header", height = 4 })
    draw_header(self, header, theme)
    header:show()
    local messages = kit.canvas(self, frame, { name = "messages", y = 5, height = frame.height - 4 - tall })
    draw_messages(self, messages, theme)
    local shown, why = messages:show()
    if not shown and why ~= "loading" then frame:print(2, 5, why) end
    composer = kit.canvas(self, frame, { name = "composer", y = frame.height - tall + 1, height = tall })
    draw_composer(self, composer, theme, lines)
    composer:show()
  end,
}
