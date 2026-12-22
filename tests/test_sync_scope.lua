-- Offline check for "Only selected Dub clips" in Auto Sync (0.15.23):
-- scope_items / count_overlaps cut out of auto_sync_pipeline.lua and run on a
-- fake `reaper`.   Run:  lua tests/test_sync_scope.lua
local here = arg[0]:match("^(.*)/[^/]*$") or "."
local src = io.open(here .. "/../auto_sync_pipeline.lua"):read("*a")
local function cut(sig)
  local a = assert(src:find(sig, 1, true), sig)
  local b = src:find("\nend\n", a, true)
  return src:sub(a, b + 4)
end
local fails = 0
local function check(name, cond)
  print((cond and "  PASS " or "  FAIL ") .. name)
  if not cond then fails = fails + 1 end
end

local env = setmetatable({ TRACK_DUB_NAME = "Dub", TRACK_VO_NAME = "VO",
                           SYNC_SCOPE = "all" }, { __index = _G })
local mark, dubtrack = { 0, 0 }, {}
env.reaper = {
  IsMediaItemSelected = function(i) return i.sel end,
  GetSet_LoopTimeRange = function() return mark[1], mark[2] end,
  time_precise = function() return os.clock() + 100 end,
}
env.find_track_by_name = function(n) return n end
env.get_items_sorted = function(t)
  return t == "VO" and env.vo or dubtrack
end
local code = cut("local function scope_items"):gsub("^local ", "") ..
             cut("local function count_overlaps"):gsub("^local ", "") ..
             "_scope_text, _scope_at = '', 0\n" ..
             cut("local function scope_summary"):gsub("^local ", "")
assert(load(code, "scope", "t", env))()

local function item(pos, len, sel, seq)
  return { item = { sel = sel }, pos = pos, len = len, seq = seq }
end
local vo = { item(0, 3600, false, 1) }
local dub = { item(0, 5, false, 1), item(10, 5, true, 2), item(20, 5, true, 3) }

local e, d = env.scope_items(vo, dub)
check("everything: both lists untouched", e == vo and d == dub)

env.SYNC_SCOPE = "selected"
e, d = env.scope_items(vo, dub)
check("no marked time: whole English", e == vo)
check("only selected clips, numbered 1..n", #d == 2 and d[1].seq == 1
      and d[2].seq == 2 and d[1].item == dub[2].item)

mark = { 2400, 2580 }
e = env.scope_items(vo, dub)
check("long English is trimmed to the mark", #e == 1 and e[1].pos == 2399.5
      and e[1].len == 181 and e[1].skip == 2399.5 and vo[1].len == 3600)
env.vo, dubtrack = vo, dub
check("summary names the mark", env.scope_summary():find("40:00 – 43:00", 1, true)
      and env.scope_summary():find("2 Dub clips (0:10)", 1, true))

local cuts = { item(2390, 5, false, 1), item(2399, 6, false, 2),
               item(2500, 4, false, 3), item(2578, 9, false, 4) }
e = env.scope_items(cuts, dub)
check("cut English: clips mostly inside stay whole", #e == 2 and e[1].pos == 2399
      and e[1].len == 6 and e[1].skip == 0 and e[2].seq == 2)

mark = { 5000, 5100 }
local none, why = env.scope_items(vo, dub)
check("mark with no English: clear message", none == nil and why:find("no English"))
none, why = env.scope_items(vo, { item(0, 5, false, 1) })
check("nothing selected: clear message", none == nil and why:find("No clip is selected"))

dubtrack = { item(0, 5), item(4, 5), item(20, 5) }
check("overlap with clips left alone is counted",
      env.count_overlaps({ dubtrack[1], dubtrack[3] }) == 1)
check("overlap among synced clips is not", env.count_overlaps(dubtrack) == 0)

print(fails == 0 and "\nGREEN" or "\nRED: " .. fails); os.exit(fails == 0 and 0 or 1)
