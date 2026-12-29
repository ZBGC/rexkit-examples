-- How your Mac is doing: rings, live charts, and your apps with their real icons. Click a ring to see its
-- chart, and CPU or Memory to sort the apps. It's one `kit.canvas`, and only looks. For macOS.
--   rex block new local.vitals.block

---@type rexkit
local kit = require("block_vitals.rexkit")

-- There is no color behind the page, so that your terminal's own background shows. Cards and lines are a little
-- white on top of it, which goes with any dark theme.
local INK, SOFT = "#ffffff", "#a0a4ae"
local CARD, LINE, LIT = 0.06, 0.09, 0.16
local BLUE, GREEN, AMBER, VIOLET, RED = "#3987e5", "#199e70", "#c98500", "#9085e9", "#e66767"
local MOST = 60 -- how many samples a chart has, 2 seconds apart

-- Says all of it every 2 seconds, for as long as the block is open. A line has a name, a tab, and values.
-- Everything that belongs to an app counts as that app.
local WATCH = [==[
printf 'chip\t%s\n' "$(sysctl -n machdep.cpu.brand_string)"
printf 'boot\t%s\n' "$(sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\).*/\1/')"
printf 'size\t%s\t%s\n' "$(sysctl -n hw.memsize)" "$(sysctl -n hw.ncpu)"
top -l 0 -s 2 -n 0 | while IFS= read -r line; do
  case $line in
    "CPU usage:"*)
      printf 'cpu\t%s\n' "$line"
      vm_stat | awk '/page size/ { size = $8 } /^Anonymous/ { used += $NF } /^Pages purgeable/ { used -= $NF }
        /wired down/ { used += $NF } /occupied by/ { used += $NF } END { printf "memory\t%.0f\n", used * size }'
      netstat -ibn | awk '$3 ~ /^<Link/ && $1 ~ /^en/ { down += $(NF - 4); up += $(NF - 1) } END { printf "net\t%.0f\t%.0f\n", down, up }'
      df -k /System/Volumes/Data | awk 'NR == 2 { printf "disk\t%.0f\t%.0f\n", $2 * 1024, $4 * 1024 }'
      pmset -g batt | awk '/%/ { match($0, /[0-9]+%/); printf "battery\t%s\t%s\n", substr($0, RSTART, RLENGTH - 1),
        /AC Power|; charging|; charged/ ? "charging" : "on battery" }'
      ps -Awwo pcpu=,rss=,comm= | awk '{
        cpu = $1; memory = $2; sub(/^ *[0-9.]+ +[0-9]+ +/, ""); path = ""; name = $0
        if (at = index(name, ".app/")) { path = substr(name, 1, at + 3); name = path }
        sub(/.*\//, "", name); sub(/\.app$/, "", name)
        cpus[name] += cpu; memories[name] += memory; if (path != "") paths[name] = path
      } END { for (name in cpus) if (cpus[name] > 0.5 || memories[name] > 100000)
        printf "app\t%s\t%s\t%.0f\t%s\n", name, cpus[name], memories[name] * 1024, paths[name] }'
      echo done ;;
  esac
done]==]

-- The icons of apps, as PNG files in base64.
local ICONS = [==[
ObjC.import("AppKit");
function run(paths) {
  const Context = $.NSGraphicsContext, all = $.NSMakeRect(0, 0, 64, 64);
  return paths.map((path) => {
    const image = $.NSWorkspace.sharedWorkspace.iconForFile(path);
    const rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
      $(), 64, 64, 8, 4, true, false, $.NSDeviceRGBColorSpace, 0, 0);
    Context.setCurrentContext(Context.graphicsContextWithBitmapImageRep(rep));
    image.drawInRectFromRectOperationFraction(all, $.NSMakeRect(0, 0, 0, 0), 2, 1);
    return path + "\t" + ObjC.unwrap(rep.representationUsingTypeProperties(4, $()).base64EncodedStringWithOptions(0));
  }).join("\n");
}]==]

-- Disks count in thousands, and all else in 1024s, as macOS does.
local function bytes(count, step)
  for _, unit in ipairs{ "B", "KB", "MB", "GB" } do
    if count < 1000 then return string.format(count < 10 and unit ~= "B" and "%.1f %s" or "%.0f %s", count, unit) end
    count = count / (step or 1024)
  end
  return string.format("%.1f TB", count)
end

local function remember(list, value)
  list[#list + 1] = value
  if #list > MOST then table.remove(list, 1) end
end

-- Takes one line of WATCH.
local function take(self, line)
  local now, words = self.cache, {}
  for word in (line .. "\t"):gmatch("(.-)\t") do words[#words + 1] = word end
  local kind, a, b = words[1], tonumber(words[2]), tonumber(words[3])
  if kind == "chip" then now.chip = words[2]
  elseif kind == "boot" then now.boot = a
  elseif kind == "size" then now.size, now.cores = a, b
  elseif kind == "cpu" then
    now.cpu, now.list = 100 - (tonumber(words[2]:match("([%d.]+)%% idle")) or 100), {}
    remember(now.cpus, now.cpu)
  elseif kind == "memory" and now.size then
    now.memory = a
    remember(now.memories, a / now.size * 100)
  elseif kind == "net" then
    local time = rex.time.monotonic()
    if now.net then
      local seconds = math.max(0.5, time - now.net.time)
      now.down, now.up = math.max(0, a - now.net.down) / seconds, math.max(0, b - now.net.up) / seconds
      remember(now.downs, now.down)
      remember(now.ups, now.up)
    end
    now.net = { down = a, up = b, time = time }
  elseif kind == "disk" then now.disk = { all = a, free = b }
  elseif kind == "battery" then now.battery = { left = a, how = words[3] }
  elseif kind == "app" and now.list then
    now.list[#now.list + 1] = { name = words[2], cpu = b / (now.cores or 1), memory = tonumber(words[4]), path = words[5] }
  elseif kind == "done" then
    now.apps = now.list
  end
end

-- The icons that `draw` missed.
local function get_icons(self)
  local wanted, command = self.cache.wanted, { "/usr/bin/osascript", "-l", "JavaScript", "-e", ICONS }
  if not next(wanted) or self.cache.busy then return end
  for path in pairs(wanted) do command[#command + 1] = path end
  self.cache.wanted, self.cache.busy = {}, true
  kit.work(self, { command = command, timeout = 20 }, function(self, result)
    self.cache.busy = nil
    for path, png in (result.text or ""):gmatch("([^\t\n]+)\t([^\n]+)") do self.cache.icons[path] = png end
    self:redraw()
  end)
end

local function glass(page, x, y, width, height, much, radius)
  page:rect(x, y, width, height, { fill = "#ffffff", opacity = much, radius = radius })
end

local function card(page, x, y, width, height, lit)
  glass(page, x, y, width, height, CARD, 14)
  if lit then page:rect(x, y, width, height, { radius = 14, stroke = lit, stroke_width = 1.5 }) end
end

-- A ring that is full at 100, with a track of its own color.
local function ring(page, x, y, radius, percent, color)
  local around = 2 * math.pi * radius
  page:svg(string.format('<circle cx="%g" cy="%g" r="%g" fill="none" stroke="%s" stroke-opacity="0.22" stroke-width="7"/>', x, y, radius, color))
  if percent > 0 then
    page:svg(string.format('<circle cx="%g" cy="%g" r="%g" fill="none" stroke="%s" stroke-width="7" stroke-linecap="round" '
      .. 'stroke-dasharray="%.1f %.1f" transform="rotate(-90 %g %g)"/>', x, y, radius, color,
      around * math.min(percent, 99.9) / 100, around * 2, x, y))
  end
end

local function tile(page, x, y, width, one, lit)
  card(page, x, y, width, 76, lit and one.color)
  ring(page, x + 38, y + 38, 22, one.percent or 0, one.color)
  local left = x + 74
  page:text(left, y + 23, one.name, { size = 12, weight = 600, fill = SOFT })
  page:text(left, y + 46, one.percent and string.format("%.0f%%", one.percent) or "–", { size = 22, weight = 700, fill = INK })
  page:text(left, y + 63, one.note or "", { size = 11, fill = SOFT, width = width - 82 })
  if one.pick then
    page:button(x, y, width, 76, function(self) self.state = { chart = one.pick, sort = one.pick } self:redraw() end)
  end
end

-- A smooth line through `values`, with its color fading below it. The newest is on the right.
local function area(page, x, y, width, height, values, top, color, id)
  if #values < 2 then return end
  local function at(i)
    return x + width - (#values - i) * width / (MOST - 1), y + height - math.min(1, values[i] / top) * height
  end
  local first_x, first_y = at(1)
  local path, last_x, last_y = { string.format("M%.1f %.1f", first_x, first_y) }, first_x, first_y
  for i = 2, #values do
    local to_x, to_y = at(i)
    local middle = (last_x + to_x) / 2
    path[i] = string.format("C%.1f %.1f %.1f %.1f %.1f %.1f", middle, last_y, middle, to_y, to_x, to_y)
    last_x, last_y = to_x, to_y
  end
  local line = table.concat(path)
  page:svg(string.format('<defs><linearGradient id="%s" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="%s" stop-opacity="0.45"/>'
    .. '<stop offset="1" stop-color="%s" stop-opacity="0.02"/></linearGradient></defs>', id, color, color))
  page:svg(string.format('<path d="%sL%.1f %.1fL%.1f %.1fZ" fill="url(#%s)"/>', line, last_x, y + height, first_x, y + height, id))
  page:svg(string.format('<path d="%s" fill="none" stroke="%s" stroke-width="2" stroke-linejoin="round"/>', line, color))
  page:circle(last_x, last_y, 4, { fill = color })
end

-- The card around a chart, with lines at the half and the top. Returns where the chart goes.
local function plot(page, x, y, width, height, title, half, top)
  card(page, x, y, width, height)
  page:text(x + 16, y + 26, title, { size = 13, weight = 600, fill = INK })
  local down, tall = y + 44, height - 74
  for i, label in ipairs{ top, half } do
    local at = down + (i - 1) * tall / 2
    glass(page, x + 16, at, width - 80, 1, LINE)
    page:text(x + width - 14, at + 4, label, { size = 10, fill = SOFT, align = "right" })
  end
  glass(page, x + 16, down + tall, width - 80, 1, LINE)
  page:text(x + 16, y + height - 12, "2 minutes ago", { size = 10, fill = SOFT })
  page:text(x + width - 64, y + height - 12, "now", { size = 10, fill = SOFT, align = "right" })
  return x + 16, down, width - 80, tall
end

local function usage_chart(self, page, x, y, width, height)
  local memory = self.state.chart == "memory"
  local title = memory and "Memory in use" or "CPU in use"
  local left, top, wide, tall = plot(page, x, y, width, height, title, "50%", "100%")
  area(page, left, top, wide, tall, memory and self.cache.memories or self.cache.cpus, 100, memory and VIOLET or BLUE, "usage")
end

local function net_chart(self, page, x, y, width, height)
  local most = 16 * 1024
  for _, list in ipairs{ self.cache.downs, self.cache.ups } do
    for _, value in ipairs(list) do while value > most do most = most * 2 end end
  end
  local left, top, wide, tall = plot(page, x, y, width, height, "Network", bytes(most / 2), bytes(most))
  local at = x + width - 16
  for _, one in ipairs{ { "up", self.cache.up, AMBER }, { "down", self.cache.down, GREEN } } do
    local text = one[1] .. " " .. bytes(one[2] or 0) .. "/s"
    page:text(at, y + 26, text, { size = 11, fill = SOFT, align = "right" })
    at = at - page:measure(text, { size = 11 }) - 10
    page:circle(at, y + 22, 4, { fill = one[3] })
    at = at - 16
  end
  area(page, left, top, wide, tall, self.cache.downs, most, GREEN, "down")
  area(page, left, top, wide, tall, self.cache.ups, most, AMBER, "up")
end

local function app_list(self, page, x, y, width, height)
  local by = self.state.sort
  card(page, x, y, width, height)
  page:text(x + 16, y + 30, "Apps", { size = 15, weight = 700, fill = INK })
  glass(page, x + width - 152, y + 12, 136, 26, CARD, 13)
  for i, one in ipairs{ { "cpu", "CPU" }, { "memory", "Memory" } } do
    local left, on = x + width - 220 + i * 68, by == one[1]
    if on then glass(page, left + 2, y + 14, 64, 22, LIT, 11) end
    page:text(left + 34, y + 29, one[2], { size = 11, weight = 600, fill = on and INK or SOFT, align = "center" })
    page:button(left, y + 8, 68, 34, function(self) self.state = { chart = self.state.chart, sort = one[1] } self:redraw() end)
  end
  local apps = {}
  for _, app in ipairs(self.cache.apps or {}) do
    if app[by] >= 0.05 then apps[#apps + 1] = app end
  end
  table.sort(apps, function(a, b) if a[by] ~= b[by] then return a[by] > b[by] end return a.name < b.name end)
  local most, wide = apps[1] and math.max(apps[1][by], 0.1) or 1, width - 32
  for i = 1, math.min(#apps, math.floor((height - 56) / 38)) do
    local app, top = apps[i], y + 50 + (i - 1) * 38
    local icon = self.cache.icons[app.path]
    if icon then
      page:svg(string.format('<image x="%g" y="%g" width="28" height="28" xlink:href="data:image/png;base64,%s"/>', x + 14, top + 2, icon))
    else
      if app.path ~= "" then self.cache.wanted[app.path] = true end
      glass(page, x + 17, top + 5, 22, 22, LINE, 6)
      page:text(x + 28, top + 20, app.name:sub(1, 1):upper(), { size = 11, weight = 700, fill = SOFT, align = "center" })
    end
    local value = by == "cpu" and string.format("%.1f%%", app.cpu) or bytes(app.memory)
    page:text(x + 52, top + 15, app.name, { size = 13, weight = 500, fill = INK, width = wide - 110 })
    page:text(x + width - 16, top + 15, value, { size = 12, fill = SOFT, align = "right" })
    glass(page, x + 52, top + 22, wide - 36, 4, LINE, 2)
    page:rect(x + 52, top + 22, math.max(4, (wide - 36) * app[by] / most), 4, { fill = by == "cpu" and BLUE or VIOLET, radius = 2 })
  end
end

local function pick(what)
  return function(self) self.state = { chart = what, sort = what } self:redraw() end
end

kit.block{
  name = "local.vitals.block",
  title = "Vitals",
  description = "Shows how busy your Mac is, and which apps are to blame.",
  live = { watch = { command = { "/bin/sh", "-c", WATCH } } },
  on_live = function(self, _, data)
    self.cache.error = data.error
    if data.text then
      for line in data.text:gmatch("[^\n]+") do take(self, line) end
      self:after(0.1, get_icons)
    end
    self:redraw()
  end,
  on = { mouse = kit.click },
  methods = {
    cpu = { title = "Show CPU", description = "Show the processor, and sort the apps by it.", keys = "c", run = pick("cpu") },
    memory = { title = "Show memory", description = "Show the memory, and sort the apps by it.", keys = "m", run = pick("memory") },
  },
  draw = function(self, frame)
    local now = self.cache
    for _, name in ipairs{ "cpus", "memories", "downs", "ups", "icons", "wanted" } do now[name] = now[name] or {} end
    if not (self.state and self.state.chart) then self.state = { chart = "cpu", sort = "memory" } end

    local page = kit.canvas(self, frame)
    local gap, x, y, width = 12, 16, 16, page.width - 32

    if page.height > 440 then
      local up = now.boot and os.time() - now.boot or 0
      page:text(x + 2, y + 20, now.chip or "Vitals", { size = 22, weight = 700, fill = INK })
      page:text(x + width - 2, y + 19, now.error or string.format("on for %d days, %d hours", math.floor(up / 86400), math.floor(up / 3600) % 24),
        { size = 12, fill = SOFT, align = "right", width = width / 2 })
      y = y + 40
    end

    local size, disk, battery = now.size or 1, now.disk, now.battery
    local tiles = {
      { name = "CPU", percent = now.cpu, color = BLUE, note = (now.cores or "–") .. " cores", pick = "cpu" },
      { name = "Memory", percent = now.memory and now.memory / size * 100, color = VIOLET, pick = "memory",
        note = now.memory and bytes(now.memory):gsub(" GB$", "") .. " of " .. bytes(size) },
      { name = "Disk", percent = disk and 100 - disk.free / disk.all * 100, color = AMBER, note = disk and bytes(disk.free, 1000) .. " free" },
    }
    if battery then
      tiles[4] = { name = "Battery", percent = battery.left, color = battery.left > 20 and GREEN or RED, note = battery.how }
    end
    local across = width < 600 and 2 or #tiles
    local wide = (width - gap * (across - 1)) / across
    for i, one in ipairs(tiles) do
      tile(page, x + (i - 1) % across * (wide + gap), y + math.floor((i - 1) / across) * (76 + gap), wide, one, self.state.chart == one.pick)
    end
    y = y + math.ceil(#tiles / across) * (76 + gap)

    local left = page.height - y - 16
    if width >= 840 and left > 300 then
      local half, tall = math.floor(width * 0.58), (left - gap) / 2
      usage_chart(self, page, x, y, half, tall)
      net_chart(self, page, x, y + tall + gap, half, tall)
      app_list(self, page, x + half + gap, y, width - half - gap, left)
    else
      local tall = left > 280 and 150 or left
      if width >= 600 then
        usage_chart(self, page, x, y, (width - gap) / 2, tall)
        net_chart(self, page, x + (width + gap) / 2, y, (width - gap) / 2, tall)
      else
        usage_chart(self, page, x, y, width, tall)
      end
      if left > 280 then app_list(self, page, x, y + tall + gap, width, left - tall - gap) end
    end

    local shown, why = page:show()
    if not shown and why ~= "loading" then frame:print(1, 1, why) end
  end,
}
