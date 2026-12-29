-- A music player that doesn't look like a terminal: any font, round corners, buttons to click, and a cover
-- that can be a picture, a GIF or a video. It shows `kit.canvas` and `kit.play`. For macOS.
--   rex block new local.player.block '{"dir":"~/Music/mix"}'
-- It plays the MP3, M4A, WAV and AIFF files in that folder, also those in Music's own folder. The cover of
-- "Artist - Title.mp3" is the GIF, MP4, MOV, PNG or JPG file with the same name.

---@type rexkit
local kit = require("block_player.rexkit")

local INK, SOFT, FAINT, PAPER, ACCENT = "#ffffff", "#a5a3b8", "#3a3850", "#15141f", "#ff6f5e"
local SOUNDS = { mp3 = true, m4a = true, wav = true, aiff = true, aif = true }
local MOVING, STILL = { "gif", "mp4", "mov" }, { "png", "jpg", "jpeg" }

-- Plays one file at a time, and takes a line for each command: play PATH, pause, resume, seek SECONDS.
-- `poll` waits for a line, so it doesn't use the processor meanwhile.
local SOUND = [==[
ObjC.import("AppKit"); ObjC.import("unistd");
ObjC.bindFunction("poll", ["int", ["void *", "unsigned int", "int"]]);
function run() {
  const input = $.NSFileHandle.fileHandleWithStandardInput, output = $.NSFileHandle.fileHandleWithStandardOutput;
  const wait = $.NSMutableData.dataWithData($.NSData.alloc.initWithBase64EncodedStringOptions("AAAAAAEAAAA=", 0));
  let sound = null, paused = false, rest = "", ended = true, last = "";
  function say(text) { if (text !== last) output.writeData($(text + "\n").dataUsingEncoding(4)); last = text; }
  say("ready");
  while (true) {
    if ($.poll(wait.mutableBytes, 1, 200) > 0) {
      const data = input.availableData;
      if (data.length == 0) return;
      rest += ObjC.unwrap($.NSString.alloc.initWithDataEncoding(data, 4));
      const lines = rest.split("\n");
      rest = lines.pop();
      for (const line of lines) {
        const word = line.split(" ")[0], value = line.slice(word.length + 1);
        if (word == "play") {
          if (sound) sound.stop;
          sound = $.NSSound.alloc.initWithContentsOfFileByReference(value, true);
          if (sound.isNil()) { sound = null; say("error"); continue; }
          sound.play; paused = false; ended = false;
        } else if (sound && word == "pause") { sound.pause; paused = true; }
        else if (sound && word == "resume") { sound.resume; paused = false; }
        else if (sound && word == "seek") sound.currentTime = +value;
      }
    }
    if (sound && !ended) {
      if (!paused && !sound.isPlaying) { ended = true; say("ended"); }
      else say("at " + sound.currentTime.toFixed(1) + " " + sound.duration.toFixed(1));
    }
  }
}]==]

local function clock(seconds)
  seconds = math.floor(seconds or 0)
  return string.format("%d:%02d", math.floor(seconds / 60), seconds % 60)
end

local function scan(self)
  local dir = (self.options.dir or "~/Music"):gsub("^~", rex.fs.home_dir())
  local names, tracks = {}, {}
  for _, entry in ipairs(rex.fs.list(dir) or {}) do names[type(entry) == "table" and entry.name or entry] = true end
  for name in pairs(names) do
    local stem, kind = name:match("^([^.].*)%.(%w+)$")
    if stem and SOUNDS[kind:lower()] then
      local artist, title = stem:match("^(.-) %- (.+)$")
      local track = { path = dir .. "/" .. name, title = title or stem, artist = artist or "Unknown artist" }
      for _, ending in ipairs(MOVING) do if names[stem .. "." .. ending] then track.clip = dir .. "/" .. stem .. "." .. ending end end
      for _, ending in ipairs(STILL) do if names[stem .. "." .. ending] then track.cover = dir .. "/" .. stem .. "." .. ending end end
      tracks[#tracks + 1] = track
    end
  end
  table.sort(tracks, function(a, b) return a.path < b.path end)
  self.cache.tracks, self.cache.dir = tracks, dir
end

local function play(self, index)
  local tracks = self.cache.tracks or {}
  if #tracks == 0 then return end
  index = (index - 1) % #tracks + 1
  self.state = { at = index }
  self.cache.playing, self.cache.started = true, true
  self.cache.time, self.cache.length = 0, nil
  self.cache.wanted = "play " .. tracks[index].path .. "\n"
  if self.cache.ready then kit.write(self, "sound", self.cache.wanted) else kit.refresh(self) end
end

local function toggle(self)
  if not self.cache.started then return play(self, self.state and self.state.at or 1) end
  self.cache.playing = not self.cache.playing
  kit.write(self, "sound", self.cache.playing and "resume\n" or "pause\n")
end

local function step(by) return function(self) play(self, (self.state and self.state.at or 1) + by) end end

local function seek(self, to)
  if not self.cache.length then return end
  self.cache.time = math.max(0, math.min(self.cache.length - 0.5, to))
  kit.write(self, "sound", string.format("seek %.1f\n", self.cache.time))
end

-- The two halves of a pause sign, or a triangle.
local function sign(page, x, y, size, playing, color)
  if playing then
    page:rect(x - size * 0.7, y - size, size * 0.5, size * 2, { fill = color, radius = 1.5 })
    page:rect(x + size * 0.2, y - size, size * 0.5, size * 2, { fill = color, radius = 1.5 })
  else
    page:svg(string.format('<path d="M%g %g L%g %g L%g %g Z" fill="%s" stroke="%s" stroke-width="2" stroke-linejoin="round"/>',
      x - size * 0.6, y - size, x + size, y, x - size * 0.6, y + size, color, color))
  end
end
local function skip(page, x, y, way)
  page:svg(string.format('<path d="M%g %g l%g 7 l%g 7 Z" fill="%s"/>', x - 6 * way, y - 7, 11 * way, -11 * way, INK))
  page:rect(way > 0 and x + 5 or x - 7.5, y - 7, 2.5, 14, { fill = INK, radius = 1 })
end

local function draw_controls(self, page, track, left)
  local width, playing = page.width - left - 24, self.cache.playing
  page:text(left, 40, self.cache.problem or (playing and "NOW PLAYING" or "PAUSED"), { size = 11, weight = 700, fill = ACCENT })
  page:text(left, 78, track.title, { font = "Avenir Next", size = 32, weight = 700, fill = INK, width = width })
  page:text(left, 104, track.artist, { font = "Georgia", size = 17, italic = true, fill = SOFT, width = width })

  local time, length = self.cache.time or 0, self.cache.length
  local done = length and math.min(1, time / length) or 0
  page:rect(left, 134, width, 6, { fill = FAINT, radius = 3 })
  page:rect(left, 134, math.max(6, width * done), 6, { fill = ACCENT, radius = 3 })
  page:circle(left + math.max(3, width * done), 137, 7, { fill = INK })
  page:text(left, 162, clock(time), { size = 12, fill = SOFT })
  page:text(left + width, 162, length and clock(length) or "–:––", { size = 12, fill = SOFT, align = "right" })
  page:button(left - 8, 122, width + 16, 30, function(self, x)
    if self.cache.length then seek(self, (x - left) / width * self.cache.length) end
  end)

  local x, y = left + width / 2, 196
  page:circle(x, y, 25, { fill = ACCENT })
  sign(page, x, y, 9, playing, INK)
  skip(page, x - 62, y, -1)
  skip(page, x + 62, y, 1)
  page:button(x - 28, y - 28, 56, 56, toggle)
  page:button(x - 84, y - 24, 44, 48, step(-1))
  page:button(x + 40, y - 24, 44, 48, step(1))
end

local function draw_list(self, page)
  local tracks, at = self.cache.tracks, self.state and self.state.at or 1
  local tall, room = 44, math.floor((page.height - 16) / 44)
  local first = math.max(1, math.min(at - math.floor(room / 2), #tracks - room + 1))
  for i = first, math.min(#tracks, first + room - 1) do
    local y, track = 8 + (i - first) * tall, tracks[i]
    if i == at then page:rect(16, y, page.width - 32, tall - 4, { fill = "#26243a", radius = 10 }) end
    if i == at and self.cache.playing then sign(page, 38, y + 20, 5, false, ACCENT)
    else page:text(38, y + 25, i, { size = 13, fill = SOFT, align = "center" }) end
    page:text(62, y + 18, track.title, { font = "Avenir Next", size = 14, weight = 600, fill = INK, width = page.width - 100 })
    page:text(62, y + 33, track.artist, { size = 11, fill = SOFT, width = page.width - 100 })
    page:button(16, y, page.width - 32, tall - 4, function(self) play(self, i) end)
  end
end

kit.block{
  name = "local.player.block",
  title = "Player",
  description = "Play the music in a folder.",
  live = function(self)
    -- Only once there is something to play.
    if not self.cache.wanted then return {} end
    return { sound = { command = { "/usr/bin/osascript", "-l", "JavaScript", "-e", SOUND }, stdin = true, restart = false } }
  end,
  on_live = function(self, _, data)
    if data.ended then
      self.cache.problem, self.cache.playing = "CAN'T PLAY SOUND HERE", false
      return
    end
    if not self.cache.ready then
      self.cache.ready = true
      kit.write(self, "sound", self.cache.wanted)
    end
    for line in (data.text or ""):gmatch("[^\n]+") do
      local time, length = line:match("^at ([%d.]+) ([%d.]+)")
      if time then self.cache.time, self.cache.length = tonumber(time), tonumber(length)
      elseif line == "ended" then step(1)(self)
      elseif line == "error" then self.cache.problem = "CAN'T PLAY THIS FILE" end
    end
  end,
  on = { mouse = kit.click },
  key = function(self, event)
    local key = event.key
    if key == "space" then toggle(self)
    elseif key == "left" then seek(self, (self.cache.time or 0) - 5)
    elseif key == "right" then seek(self, (self.cache.time or 0) + 5)
    elseif key == "up" or key == "p" then step(-1)(self)
    elseif key == "down" or key == "n" then step(1)(self) end
  end,
  draw = function(self, frame)
    if not self.cache.tracks then
      self.cache.tracks = {}
      self:after(0, scan)
    end
    local tracks = self.cache.tracks
    local track = tracks[self.state and self.state.at or 1] or tracks[1]
    if not track then
      local page = kit.canvas(self, frame, { name = "empty" })
      page:rect(0, 0, page.width, page.height, { fill = PAPER, radius = 16 })
      page:text(page.width / 2, page.height / 2, "No music here yet", { font = "Avenir Next", size = 24, weight = 700, fill = INK, align = "center" })
      page:text(page.width / 2, page.height / 2 + 26, self.cache.dir or "", { size = 13, fill = SOFT, align = "center" })
      page:show()
      return
    end

    -- The cover is beside the canvases, not on one: each cell can show only one picture.
    local top = 15
    local cover = (track.clip or track.cover) and frame.width >= 60 and 30 or 0
    if cover > 0 then
      local at = { width = cover, height = top, paused = track.clip and not self.cache.playing }
      if track.clip then kit.play(self, frame, track.clip, at) else kit.image(self, frame, track.cover, at) end
    end
    local controls = kit.canvas(self, frame, { name = "controls", x = cover + (cover > 0 and 2 or 1), height = top })
    controls:rect(0, 0, controls.width, controls.height, { fill = PAPER, radius = 16 })
    draw_controls(self, controls, track, 24)
    local shown, why = controls:show()
    if not shown then frame:print(2, 1, why) end
    local list = kit.canvas(self, frame, { name = "list", y = top + 1 })
    list:rect(0, 4, list.width, list.height - 4, { fill = PAPER, radius = 16 })
    draw_list(self, list)
    list:show()
  end,
}
