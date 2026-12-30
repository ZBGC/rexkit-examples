-- How your Mac is doing: rings, live charts, and your apps with their real icons. Click a ring to see its
-- chart, and CPU or Memory to sort the apps. It's made of the kit's ready-made parts, and only looks. For macOS.
--   rex block new local.vitals.block

---@type rexkit
local kit = require("block_vitals.rexkit")

local ui = kit.ui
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

local function prepare(self)
  for _, name in ipairs{ "cpus", "memories", "downs", "ups", "icons", "wanted" } do self.cache[name] = self.cache[name] or {} end
  if not (self.state and self.state.chart) then self.state = { chart = "cpu", sort = "memory" } end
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

-- The icons that the list missed.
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

local function pick(what)
  return function(self) self.state = { chart = what, sort = what } end
end

local function percent(value) return string.format("%.0f%%", value) end

local function rings(self)
  local now, chart = self.cache, self.state.chart
  local function ring(name, value, color, note, what)
    return ui.card{
      selected = what and chart == what, color = color, on_press = what and pick(what),
      ui.ring{ name, value = value, color = color, note = note },
    }
  end
  local disk, battery = now.disk, now.battery
  return ui.grid{
    min = 150,
    ring("CPU", now.cpu and now.cpu / 100, "blue", (now.cores or "–") .. " cores", "cpu"),
    ring("Memory", now.memory and now.memory / now.size, "violet",
      now.memory and bytes(now.memory):gsub(" GB$", "") .. " of " .. bytes(now.size), "memory"),
    ring("Disk", disk and 1 - disk.free / disk.all, "amber", disk and bytes(disk.free, 1000) .. " free"),
    battery and ring("Battery", battery.left / 100, battery.left > 20 and "green" or "red", battery.how),
  }
end

local AGO = { "2 minutes ago", "now" }

local function usage(self)
  local memory = self.state.chart == "memory"
  return ui.card{
    grow = true, title = memory and "Memory in use" or "CPU in use",
    ui.chart{
      grow = true, name = memory and "Memory" or "CPU", values = memory and self.cache.memories or self.cache.cpus,
      color = memory and "violet" or "blue", max = 100, count = MOST, labels = AGO, format = percent,
    },
  }
end

local function network(self)
  local most = 16 * 1024
  for _, list in ipairs{ self.cache.downs, self.cache.ups } do
    for _, value in ipairs(list) do while value > most do most = most * 2 end end
  end
  return ui.card{
    grow = true, title = "Network",
    ui.chart{
      grow = true, max = most, count = MOST, labels = AGO, format = bytes,
      series = {
        { name = "down", label = bytes(self.cache.down or 0) .. "/s", values = self.cache.downs, color = "green" },
        { name = "up", label = bytes(self.cache.up or 0) .. "/s", values = self.cache.ups, color = "amber" },
      },
    },
  }
end

local function app_list(self)
  local by, apps = self.state.sort, {}
  for _, app in ipairs(self.cache.apps or {}) do
    if app[by] >= 0.05 then apps[#apps + 1] = app end
  end
  table.sort(apps, function(a, b) if a[by] ~= b[by] then return a[by] > b[by] end return a.name < b.name end)
  local most = apps[1] and math.max(apps[1][by], 0.1) or 1
  return ui.card{
    grow = true, share = 0.42,
    ui.row{
      ui.title{ "Apps", size = 15, grow = true },
      ui.tabs{
        items = { "CPU", "Memory" }, selected = by == "cpu" and 1 or 2,
        on_select = function(self, i) self.state = { chart = self.state.chart, sort = i == 1 and "cpu" or "memory" } end,
      },
    },
    ui.list{
      grow = true, items = apps, color = by == "cpu" and "blue" or "violet", empty = "Looking…",
      row = function(app)
        local icon = self.cache.icons[app.path]
        if not icon and app.path ~= "" then self.cache.wanted[app.path] = true end
        return {
          text = app.name, value = by == "cpu" and string.format("%.1f%%", app.cpu) or bytes(app.memory), bar = app[by] / most,
          icon = icon, letter = app.name:sub(1, 1):upper(),
        }
      end,
    },
  }
end

kit.block{
  name = "local.vitals.block",
  title = "Vitals",
  description = "Shows how busy your Mac is, and which apps are to blame.",
  live = { watch = { command = { "/bin/sh", "-c", WATCH } } },
  on_live = function(self, _, data)
    self.cache.error = data.error
    if data.text then
      prepare(self)
      for line in data.text:gmatch("[^\n]+") do take(self, line) end
      self:after(0.1, get_icons)
    end
    self:redraw()
  end,
  methods = {
    cpu = { title = "Show CPU", description = "Show the processor, and sort the apps by it.", keys = "c", run = pick("cpu") },
    memory = { title = "Show memory", description = "Show the memory, and sort the apps by it.", keys = "m", run = pick("memory") },
  },
  ui = function(self, size)
    prepare(self)
    local now = self.cache
    local up = now.boot and os.time() - now.boot or 0
    local on = string.format("on for %d days, %d hours", math.floor(up / 86400), math.floor(up / 3600) % 24)
    local top = size.height > 440 and ui.row{
      ui.title{ now.chip or "Vitals" }, ui.text{ now.error or on, size = 12, color = "soft", align = "right", grow = true },
    }
    if size.width >= 872 then
      return ui.column{
        top, rings(self),
        ui.row{ grow = true, ui.column{ share = 0.58, usage(self), network(self) }, app_list(self) },
      }
    end
    return ui.column{ top, rings(self), ui.row{ stack = 600, usage(self), size.width >= 632 and network(self) }, app_list(self) }
  end,
}
