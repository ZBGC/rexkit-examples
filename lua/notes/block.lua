-- Your Markdown notes beside your work: an Obsidian vault, or any folder.
--   rex block new local.notes.block                       your open Obsidian vault
--   rex block new local.notes.block '{"dir":"~/notes"}'   another folder
-- Other blocks can send it text, which it adds to the end of "Rex Inbox.md".

local kit = require("block_notes.rexkit")
local style = rex.tui.style
local bold, dim, amber = style{ bold = true }, style{ dim = true }, style{ fg = "#e0a050" }
local INBOX = "Rex Inbox"
local WINDOWS = package.config:sub(1, 1) == "\\"

-- The folder of the vault that Obsidian has open, or else the one it had open last.
local function obsidian()
  local home = rex.fs.home_dir()
  local files = {
    home .. "/Library/Application Support/obsidian/obsidian.json",
    home .. "/.config/obsidian/obsidian.json",
    (os.getenv("APPDATA") or home) .. "/obsidian/obsidian.json",
  }
  for _, file in ipairs(files) do
    local text = rex.fs.exists(file) and rex.fs.read(file)
    local best
    for _, vault in pairs((text and rex.json.decode(text) or {}).vaults or {}) do
      local newer = not best or (vault.open and not best.open)
        or (vault.open == best.open and (vault.ts or 0) > (best.ts or 0))
      if newer then best = vault end
    end
    if best then return best.path end
  end
end

local function folder(self)
  if not self.cache.dir then
    local dir = (self.options or {}).dir or obsidian()
    self.cache.vault = not (self.options or {}).dir and dir ~= nil
    self.cache.dir = dir and dir:gsub("^~", rex.fs.home_dir()) or nil
  end
  return self.cache.dir
end

-- Lists the notes, with the latest first.
local function look(self)
  local notes, root = {}, folder(self)
  local function visit(dir, prefix, depth)
    for _, entry in ipairs(rex.fs.list(dir) or {}) do
      local path = dir .. "/" .. entry.name
      if entry.name:sub(1, 1) ~= "." then
        if entry.kind == "directory" and depth < 8 then
          visit(path, prefix .. entry.name .. "/", depth + 1)
        elseif entry.name:lower():match("%.md$") then
          local mtime = (rex.fs.stat(path) or {}).mtime or 0
          notes[#notes + 1] = { name = prefix .. entry.name:sub(1, -4), path = path, mtime = mtime }
        end
      end
    end
  end
  if root then visit(root, "", 0) end
  table.sort(notes, function(a, b) return a.mtime > b.mtime end)
  self.cache.notes = notes
end

local function matching(self)
  local found, words = {}, (self.cache.search or ""):lower()
  for _, note in ipairs(self.cache.notes or {}) do
    if words == "" or note.name:lower():find(words, 1, true) or (self.cache.inside or {})[note.path] then
      found[#found + 1] = note
    end
  end
  return found
end

local function read(self, note)
  self.cache.open = note
  self.cache.view = rex.tui.text_view{ text = rex.fs.read(note.path) or "", wrap = true }
end

local function add(self, text)
  local root = folder(self)
  if not root then error("there is no folder for notes", 0) end
  local file, err = io.open(root .. "/" .. INBOX .. ".md", "a")
  if not file then error(err, 0) end
  file:write(text, "\n\n")
  file:close()
  look(self)
  self.cache.message = "Added to " .. INBOX
end

local function open_in_app(self, note)
  local link = note.path:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end)
  link = self.cache.vault and "obsidian://open?path=" .. link or note.path
  local program = WINDOWS and { "rundll32", "url.dll,FileProtocolHandler" }
    or { rex.fs.exists("/usr/bin/open") and "/usr/bin/open" or "xdg-open" }
  program[#program + 1] = link
  local result, err = rex.exec(program, { timeout = 5 })
  if not result then self.cache.message = err
  elseif not result.ok then self.cache.message = result.stderr end
end

local function start(self)
  if self.cache.timer then return end
  self.cache.timer = self:every(10, look)
  self:after(0, look)
end

kit.block{
  name = "local.notes.block",
  title = "Notes",
  description = "Your Obsidian vault, or any folder of Markdown notes.",
  create = start,

  accepts = {
    selection = {
      title = "Save to notes",
      run = function(self, data)
        local text = tostring(data.text or "")
        local place = data.path and data.path .. (data.line and ":" .. data.line or "")
        local note = data.note and data.note ~= "" and data.note .. "\n" or ""
        add(self, note .. "> " .. text:gsub("\n", "\n> ") .. (place and "\n> " .. place or ""))
      end,
    },
    ["selection.get"] = {
      title = "The selected note",
      run = function(self)
        local note = self.cache.open or matching(self)[self.cache.at or 1]
        local text = note and rex.fs.read(note.path)
        return text and { directory = folder(self), path = note.name .. ".md", text = text:sub(1, 8000) }
      end,
    },
  },

  draw = function(self, frame)
    start(self)
    local head, body = frame:cut_top(1)
    local foot
    body, foot = body:cut_bottom(1)
    if self.cache.open then
      head:print(1, 1, bold(self.cache.open.name))
      body:text_view(self.cache.view)
      return foot:hints{ { key = "esc", label = "back" }, { key = "o", label = "open in app" } }
    end
    local notes, root = matching(self), self.cache.dir
    head:print(1, 1, bold(root and root:match("([^/\\]+)[/\\]*$") or "Notes"))
    head:print_right(1, dim(#notes .. " notes"))
    if not self.cache.notes then body:print(1, 2, dim("Looking…"))
    elseif not root then body:print(1, 2, dim('Obsidian has no vault here. Open it with options: {"dir":"~/notes"}'))
    elseif #notes == 0 then body:print(1, 2, dim("No notes")) end
    self.cache.at = math.max(1, math.min(#notes, self.cache.at or 1))
    self.cache.list = body:list{
      items = notes,
      selected = self.cache.at,
      last = self.cache.list,
      row = function(note)
        local dir, name = note.name:match("^(.*/)([^/]+)$")
        return { name or note.name, dim(dir or "") }
      end,
      columns = { {}, {} },
    }
    if self.cache.message then foot:print(1, 1, amber(self.cache.message))
    elseif self.cache.search then foot:print(1, 1, amber(self.cache.search), dim("  esc shows all"))
    else
      foot:hints{ { key = "enter", label = "read" }, { key = "/", label = "search" }, { key = "a", label = "add" }, { key = "o", label = "open in app" } }
    end
  end,

  key = function(self, event)
    self.cache.message = nil
    if self.cache.open then
      if event.key == "esc" then self.cache.open = nil else self.cache.view:key(event) end
      return
    end
    local note = matching(self)[self.cache.at or 1]
    if event.key == "up" then self.cache.at = math.max(1, (self.cache.at or 1) - 1)
    elseif event.key == "down" then self.cache.at = (self.cache.at or 1) + 1
    elseif event.key == "enter" and note then read(self, note)
    elseif event.key == "esc" then self.cache.search, self.cache.inside = nil, nil
    end
  end,
  on = {
    mouse = function(self, event)
      if event.kind == "wheel" then
        if self.cache.open then self.cache.view:scroll((event.dy or 0) * 3)
        else self.cache.at = math.max(1, (self.cache.at or 1) + (event.dy or 0)) end
      end
    end,
  },

  methods = {
    search = {
      title = "Search",
      description = "Find notes by name or by what is in them.",
      keys = "/",
      run = function(self)
        local text = self:input{ title = "Search: ", text = self.cache.search or "" }
        if not text then return end
        self.cache.open, self.cache.at = nil, 1
        self.cache.search, self.cache.inside = text ~= "" and text or nil, {}
        if text == "" then return end
        for _, note in ipairs(self.cache.notes or {}) do
          local inside = rex.fs.read(note.path) or ""
          if inside:lower():find(text:lower(), 1, true) then self.cache.inside[note.path] = true end
        end
      end,
    },
    add = {
      title = "Add a Note",
      description = "Add a line to the inbox note.",
      keys = "a",
      run = function(self)
        local text = self:input{ title = "Add to " .. INBOX .. ": " }
        if text and text ~= "" then add(self, text) end
      end,
    },
    open_in_app = {
      title = "Open in App",
      description = "Open the note in Obsidian, or in your Markdown app.",
      keys = "o",
      run = function(self)
        local note = self.cache.open or matching(self)[self.cache.at or 1]
        if note then open_in_app(self, note) end
      end,
    },
  },
}
