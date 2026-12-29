-- A GUI for `git status`: what changed in a project, and a button to stage it. Change FOLDER first.
-- Step by step: https://github.com/ZBGC/rexkit/blob/main/docs/first-gui.md

---@type rexkit
local kit = require("block_git_panel.rexkit")

local FOLDER = "/path/to/your/project" -- change this to one of yours
local COLORS = { M = "#ffb454", A = "#7fd88f", D = "#ff6f6f", ["?"] = "#7aa2f7" }

-- Turns git's text into a branch and a list of files.
local function read(text)
  local branch, files = "?", {}
  for line in text:gmatch("[^\n]+") do
    local kind, name = line:match("^(..) (.+)$")
    if kind == "##" then
      branch = name:gsub("%.%.%..*", "")
    elseif kind then
      files[#files + 1] = {
        name = name:gsub('"', ""),
        letter = kind:match("%S"),
        staged = kind:find("^[MADR]") ~= nil,
      }
    end
  end
  return branch, files
end

local function stage(self)
  kit.work(self, { command = { "git", "add", "--all" }, cwd = FOLDER }, function(self, result)
    self.cache.error = result.error
    kit.sound(self, result.error and "error" or "done")
    self:redraw()
  end)
end

kit.block{
  name = "local.git-panel.block",
  title = "Git panel",
  description = "Shows what changed in a project.",
  live = {
    status = { command = { "git", "status", "--porcelain", "--branch" }, cwd = FOLDER, every = 2 },
  },
  on_live = function(self, key, data)
    self.cache.error = data.error
    self.cache.branch, self.cache.files = read(data.text)
  end,
  on = { mouse = kit.click },
  methods = {
    stage = { title = "Stage all", description = "Stage every change.", keys = "s", run = stage },
  },
  draw = function(self, frame)
    local page = kit.canvas(self, frame)
    page:rect(0, 0, page.width, page.height, { fill = "#15141f" })
    page:text(24, 44, self.cache.branch or "Waiting for git", { size = 26, weight = 700, fill = "#ffffff", width = page.width - 160 })

    page:rect(page.width - 124, 24, 100, 32, { fill = "#6c5ce7", radius = 16 })
    page:text(page.width - 74, 45, "Stage all", { size = 13, weight = 600, fill = "#ffffff", align = "center" })
    page:button(page.width - 124, 24, 100, 32, stage)

    local files = self.cache.files or {}
    local note = self.cache.error or #files .. " changed files"
    page:text(24, 68, note, { size = 13, fill = "#8d8aa5", width = page.width - 48 })

    for i, file in ipairs(files) do
      local y = 90 + (i - 1) * 40
      page:rect(24, y, page.width - 48, 34, { fill = "#211f30", radius = 9 })
      page:circle(44, y + 17, 9, { fill = COLORS[file.letter] or "#8d8aa5" })
      page:text(44, y + 21, file.letter, { size = 11, weight = 700, fill = "#15141f", align = "center" })
      page:text(64, y + 22, file.name, { size = 14, fill = "#ffffff", width = page.width - 160 })
      if file.staged then
        page:text(page.width - 38, y + 22, "staged", { size = 12, fill = "#7fd88f", align = "right" })
      end
    end

    local shown, why = page:show()
    if not shown and why ~= "loading" then frame:print(1, 1, why) end
  end,
}
