-- Pick, rate and caption photos. It shows what the kit adds: pictures inside a block, files that you drop
-- in or drag out, and slow work beside it. For macOS. The captions need Claude Code.
--   rex block new local.photos.block '{"dir":"~/Pictures/trip"}'   the first 60 pictures in a folder
--   rex block new local.photos.block                               then drop some in

---@type rexkit
local kit = require("block_photos.rexkit")
local style = rex.tui.style
local dim, bold = style{ fg = "#8a8f98" }, style{ bold = true }
local gold, green, red = style{ fg = "#e0a100", bold = true }, style{ fg = "#1f9d55", bold = true }, style{ fg = "#d64545", bold = true }
local blue = style{ fg = "#3b7cff", bold = true }

-- Makes a small copy of each picture, and prints what we show about it.
local SCAN = [[
out="${TMPDIR:-/tmp}/rexkit-photos"; mkdir -p "$out"; dir=$1; shift
command -v sips >/dev/null || { echo "This block needs macOS" >&2; exit 1; }
if [ -n "$dir" ]; then
  for f in "$dir"/*; do
    case $f in *.[jJ][pP][gG]|*.[jJ][pP][eE][gG]|*.[pP][nN][gG]|*.[hH][eE][iI][cC]) set -- "$@" "$f";; esac
    [ $# -ge 60 ] && break
  done
fi
for f in "$@"; do
  [ -f "$f" ] || continue
  id=$(printf %s "$f" | cksum | cut -d' ' -f1)
  sips -s format png -Z 480 "$f" --out "$out/$id.png" >/dev/null 2>&1 || continue
  sips -s format bmp -z 5 5 "$out/$id.png" --out "$out/$id.bmp" >/dev/null 2>&1
  size=$(sips -g pixelWidth -g pixelHeight "$f" | awk '/pixel/{printf "%s ",$2}')
  printf '%s\t%s\t%s\t%s\t%s\n' "$f" "$out/$id.png" "$size" "$(du -k "$f" | cut -f1)" "$(xxd -p "$out/$id.bmp" | tr -d '\n')"
done
]]

-- Up to six colors of the picture that aren't too much alike.
local function palette(hex)
  local bytes = {}
  for pair in hex:gmatch("%x%x") do bytes[#bytes + 1] = tonumber(pair, 16) end
  if #bytes < 60 then return {} end
  local at, step = bytes[11] + bytes[12] * 256 + 1, bytes[29] / 8
  local row, found = math.ceil(5 * step / 4) * 4, {}
  for limit = 60, 15, -15 do
    for y = 0, 4 do
      for x = 0, 4 do
        local i = at + y * row + x * step
        local b, g, r = bytes[i], bytes[i + 1], bytes[i + 2]
        local new = r ~= nil
        for _, c in ipairs(found) do
          if new and math.abs(c[1] - r) + math.abs(c[2] - g) + math.abs(c[3] - b) < limit then new = false end
        end
        if new and #found < 6 then found[#found + 1] = { r, g, b } end
      end
    end
  end
  for i, c in ipairs(found) do found[i] = string.format("#%02x%02x%02x", c[1], c[2], c[3]) end
  return found
end

local function wrap(text, width)
  local lines, line = {}, ""
  for word in text:gmatch("%S+") do
    if #line + #word + 1 > width and line ~= "" then lines[#lines + 1], line = line, "" end
    line = line == "" and word or line .. " " .. word
  end
  if line ~= "" then lines[#lines + 1] = line end
  return lines
end

local function photos(self) return self.cache.photos or {} end
local function current(self) return photos(self)[self.state.at or 1] end
local function save(self, changes)
  local state = {}
  for key, value in pairs(self.state or {}) do state[key] = value end
  for key, value in pairs(changes) do state[key] = value end
  self.state = state
end
local function mark(self, changes)
  local photo = current(self)
  if not photo then return end
  local marks, one = {}, {}
  for path, value in pairs(self.state.marks or {}) do marks[path] = value end
  for key, value in pairs(marks[photo.path] or {}) do one[key] = value end
  for key, value in pairs(changes) do one[key] = value end
  marks[photo.path] = one
  save(self, { marks = marks })
end
local function marked(self, photo) return (self.state.marks or {})[photo.path] or {} end
local function move(self, to)
  if #photos(self) > 0 then save(self, { at = (to - 1) % #photos(self) + 1 }) end
end

local function scan(self, paths, select)
  local dir = not select and self.options.dir or ""
  local command = { "/bin/sh", "-c", SCAN, "photos", (dir:gsub("^~", rex.fs.home_dir())) }
  for _, path in ipairs(paths) do command[#command + 1] = path end
  self.cache.busy = true
  kit.work(self, { command = command, timeout = 120 }, function(_, result)
    self.cache.busy, self.cache.problem = nil, result.error
    local list = photos(self)
    for line in (result.text or ""):gmatch("[^\n]+") do
      local path, thumb, size, kb, hex = line:match("^(.-)\t(.-)\t(.-)\t(.-)\t(.*)$")
      if path then
        local wide, tall = size:match("(%d+) (%d+)")
        local at = #list + 1
        for i, photo in ipairs(list) do if photo.path == path then at = i end end
        list[at] = { path = path, name = path:match("[^/]+$"), thumb = thumb, wide = wide, tall = tall,
          kb = tonumber(kb), colors = palette(hex) }
        if select then save(self, { at = at }) end
      end
    end
    self.cache.photos = list
    self:redraw()
  end)
end

local function start(self)
  if self.cache.started then return end
  self.cache.started = true
  local paths, seen = {}, {}
  local function add(path) if not seen[path] then seen[path] = true paths[#paths + 1] = path end end
  for _, path in ipairs(self.options.photos or {}) do add(path) end
  for _, path in ipairs(self.state.added or {}) do add(path) end
  scan(self, paths)
end

local function ask(self)
  local photo = current(self)
  if not photo or self.cache.asking then return end
  self.cache.asking = photo.path
  local prompt = "Read the picture at " .. photo.thumb
    .. " and reply with only a caption for it, vivid and at most 25 words, without quotes."
  kit.work(self, {
    command = { "/bin/zsh", "-lc", 'exec claude -p "$1" --model haiku --allowedTools Read </dev/null', "photos", prompt },
    cwd = photo.thumb:match("^(.*)/"), timeout = 90,
  }, function(_, result)
    self.cache.asking = nil
    local at = self.state.at
    for i, one in ipairs(photos(self)) do if one.path == photo.path then self.state.at = i end end
    mark(self, { caption = result.error and ("Claude didn't answer: " .. result.error) or result.text })
    save(self, { at = at })
    self:redraw()
  end)
end

local function export(self)
  local command = { "/bin/sh", "-c", 'd=$1; shift; mkdir -p "$d" && cp -n "$@" "$d"/; ls "$d" | wc -l', "photos" }
  local first = photos(self)[1]
  local folder = first and first.path:match("^(.*)/") .. "/Keepers"
  command[#command + 1] = folder
  local count = 0
  for _, photo in ipairs(photos(self)) do
    if marked(self, photo).keep == true then count = count + 1 command[#command + 1] = photo.path end
  end
  if count == 0 or not folder then self.cache.note = "Press k on a photo to keep it first" return end
  kit.work(self, { command = command }, function(_, result)
    self.cache.note = result.error or (count .. " copied to the folder Keepers")
    self:redraw()
  end)
end

kit.block{
  name = "local.photos.block",
  title = "Photo Desk",
  description = "Pick, rate and caption photos.",
  opens = { "image/*" },
  drops = { "image/*" },
  on_open = function(self, items)
    local paths, added = {}, {}
    for i, path in ipairs(self.state.added or {}) do added[i] = path end
    for i, item in ipairs(items) do paths[i] = item.path added[#added + 1] = item.path end
    save(self, { added = added })
    scan(self, paths, true)
  end,
  drags = function(self, at)
    for _, hit in ipairs(self.cache.hits or {}) do
      if hit.photo and at.x >= hit.x and at.x < hit.x + hit.w and at.y >= hit.y and at.y < hit.y + hit.h then
        return photos(self)[hit.photo] and photos(self)[hit.photo].path
      end
    end
  end,
  on = {
    mouse = function(self, event)
      if event.kind ~= "press" then return end
      for _, hit in ipairs(self.cache.hits or {}) do
        if event.x >= hit.x and event.x < hit.x + hit.w and event.y >= hit.y and event.y < hit.y + hit.h then
          if hit.stars then mark(self, { stars = hit.stars }) elseif hit.photo then move(self, hit.photo) end
          return
        end
      end
    end,
  },
  key = function(self, event)
    local key = event.key
    self.cache.note = nil
    if key == "left" then move(self, (self.state.at or 1) - 1)
    elseif key == "right" or key == "space" then move(self, (self.state.at or 1) + 1)
    elseif key:match("^[0-5]$") then mark(self, { stars = tonumber(key) })
    elseif key == "k" then mark(self, { keep = true })
    elseif key == "x" then mark(self, { keep = false })
    elseif key == "a" then ask(self)
    elseif key == "e" then export(self) end
  end,
  draw = function(self, frame)
    self.state = self.state or {}
    if not self.cache.started then self:after(0, start) end
    local hits, list, at = {}, photos(self), self.state.at or 1
    self.cache.hits = hits
    local photo = list[at]
    if not photo then
      frame:print(3, 2, bold("Photo Desk"))
      frame:print(3, 4, dim(self.cache.busy and "Getting your photos ready…" or self.cache.problem or "Drop photos here"))
      return
    end
    local kept, out = 0, 0
    for _, one in ipairs(list) do
      local keep = marked(self, one).keep
      if keep then kept = kept + 1 elseif keep == false then out = out + 1 end
    end
    frame:print(3, 1, bold("Photo Desk"), dim("   " .. #list .. " photos   "), green(kept .. " kept"), dim("   "), red(out .. " out"),
      dim(self.cache.busy and "   adding…" or ""))

    local strip, side = 8, frame.width >= 60 and math.max(26, math.min(36, math.floor(frame.width * 0.28))) or 0
    local wide, tall = frame.width - side - 5, frame.height - strip - 5
    local columns, rows = kit.image(self, frame, photo.path, { x = 3, y = 3, width = wide, height = tall })
    if columns then hits[#hits + 1] = { x = 3, y = 3, w = columns, h = rows, photo = at }
      self.cache.rows = rows
    else frame:print(3, 3, dim(rows)) end

    local mine = marked(self, photo)
    if side > 0 then
      local x, y = 3 + (columns or wide) + 3, 3
      local room = math.min(44, frame.width - x)
      frame:print(x, y, bold(photo.name:sub(1, room)))
      frame:print(x, y + 1, dim(photo.wide .. " × " .. photo.tall .. "   " .. photo.kb .. " KB"))
      for i = 1, 5 do
        local on = i <= (mine.stars or 0)
        frame:print(x + (i - 1) * 3, y + 3, (on and gold or dim)(on and "★" or "☆"))
        hits[#hits + 1] = { x = x + (i - 1) * 3, y = y + 3, w = 3, h = 1, stars = i }
      end
      if mine.keep == true then frame:print(x, y + 5, green("✓ Keeping"))
      elseif mine.keep == false then frame:print(x, y + 5, red("✗ Out"))
      else frame:print(x, y + 5, dim("Not decided")) end
      frame:print(x, y + 7, dim("Colors"))
      local wide_one = math.max(3, math.min(6, math.floor(room / 6)))
      for i, color in ipairs(photo.colors) do
        for row = 0, 1 do frame:print(x + (i - 1) * wide_one, y + 8 + row, style{ bg = color }((" "):rep(wide_one))) end
      end
      frame:print(x, y + 11, dim("Caption"))
      local text = self.cache.asking == photo.path and "Claude is looking…" or mine.caption or "Press a to ask Claude"
      for i, line in ipairs(wrap(text, room)) do
        if y + 11 + i < math.min(frame.height - strip, math.max(18, (self.cache.rows or tall) + 4)) then frame:print(x, y + 11 + i, (mine.caption and self.cache.asking ~= photo.path) and line or dim(line)) end
      end
    end

    local y, one = math.min(frame.height - strip, math.max(18, (self.cache.rows or tall) + 4)), 19
    local fit = math.max(1, math.floor((frame.width - 4) / one))
    local first = math.max(1, math.min(at - math.floor(fit / 2), #list - fit + 1))
    for i = first, math.min(#list, first + fit - 1) do
      local x, item = 3 + (i - first) * one, list[i]
      local w, h = kit.image(self, frame, item.thumb, { x = x, y = y, width = one - 3, height = 5 })
      hits[#hits + 1] = { x = x, y = y, w = one - 2, h = 6, photo = i }
      if not w then w, h = one - 3, 5 end
      local its = marked(self, item)
      local flag = its.keep == true and green("✓ ") or its.keep == false and red("✗ ") or dim("  ")
      if i == at then frame:print(x, y + h, blue(("━"):rep(w))) end
      frame:print(x, y + 6, flag, gold(("★"):rep(its.stars or 0)))
    end
    if self.cache.note then frame:print(3, frame.height, bold(self.cache.note)) return end
    frame:row(frame.height):hints{ { key = "←→", label = "browse" }, { key = "1-5", label = "stars" }, { key = "k", label = "keep" },
      { key = "x", label = "out" }, { key = "a", label = "ask Claude" }, { key = "e", label = "copy keepers" } }
  end,
}
