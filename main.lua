-- Taskmaster for ArcheAge Classic
--
-- Your own checklist of daily tasks plus play-time timers, in one small window.
--
-- Main window: the title with done/total and a progress bar, the timers, an "All"
-- checkbox and your tasks. Click a task to tick it. The cog opens Settings, the
-- icon next to it minimizes. Drag the title to move the window (unless locked).
--
-- Settings: add tasks; while Settings is open each task shows move up / move down /
-- remove buttons, and clicking a task loads it for renaming. Timers, grace period,
-- idle pause, background opacity, window lock and chat messages are set here too.
--
-- Daily tasks ("Untick at daily reset", on by default for new tasks) untick at the
-- daily reset, midnight US Eastern with daylight saving: by default at your next
-- login after the reset, or optionally right at the reset.
--
-- Timers:
--   Today: total of all sessions since the daily reset.
--   Session: survives character switches; a crash, disconnect or short break doesn't
--     end it if you're back within the disconnect grace period. Only time with the
--     game running counts.
--   Since last task: time since you last ticked a task (or the session started).
--     Ticking a task also shows how long it took.
-- All three pause while you're Away (a buff named "Away"/"AFK") or idle (no movement,
-- clicks or casts for the "Idle pause" time; that idle time itself still counts).
local api = require("api")

local taskmaster_addon = {
  name = "Taskmaster",
  author = "Leviathan",
  version = "1.5.4",
  desc = "Daily task checklist with progress, play-time timers and time per task.",
}

local SETTINGS_ID = "taskmaster"
-- Earlier names of this addon, newest first, to bring settings over from
local MAX_TASKS = 25
local MAX_NAME = 40
local MAX_ERRORS_SHOWN = 3

local WIN_W = 280
local ROW_H = 22
local HEADER_H = 38
local LIST_TOP = 44
local TIMER_ROW_H = 20
local BOTTOM_PAD = 8
local PANEL_W = 300
local HOVER_CHECK_MS = 150
local RESET_CHECK_MS = 60000
local TICK_MS = 1000
local QUEST_CHECK_MS = 5000
local SAVE_EVERY_MS = 30000
local GRACE_CHOICES = { 5, 10, 15, 30, 60 } -- minutes
local DEFAULT_GRACE = 15
local IDLE_CHOICES = { 0, 5, 10, 15, 30 } -- minutes, 0 = off
local DEFAULT_IDLE = 10
local ACTIVITY_EVENTS = { "MOUSE_DOWN", "SPELLCAST_START", "SPELLCAST_SUCCEEDED" }

local GOLD = { 0.86, 0.69, 0.33 }
local DIM = { 0.72, 0.70, 0.66 }
local DONE = { 0.45, 0.80, 0.45 }
local FADED = { 0.50, 0.49, 0.46 } -- finished tasks: greyed so open ones stand out
local RED = { 0.90, 0.35, 0.30 }
local BRIGHT = { 0.97, 0.95, 0.90 }
local VALUE_X = 120 -- timer values line up in a column here

local settings
local win
-- Layout guesses and window-positioning state (kept in tables: Lua allows only
-- 200 locals per file)
local K = {
  TIMER_CHAR_W = 7.5,     -- rough width of a title-bar timer character
  TITLE_CHAR_W = 8.5,     -- rough width of a title character, for the shrunken title bar
  PANEL_SCALE_MS = 1000,  -- keep re-applying Size to Settings this long after it opens
  PANEL_FRAME_TOP = 0,    -- how far the Settings frame sticks out above its reported top
  MAX_LINKS = 30,         -- quests per task
}
local S = {
  panelLive = false,      -- Settings window actually shown (it may be parked off screen)
  panelNative = false,    -- Settings is the game's own window
  panelScaleMs = 0,
  panelFixTries = 0,
  needPlace = true,       -- place the window on its saved screen spot next frame
  placeTries = 0, placeX = nil, placeY = nil, lastAnchor = nil, gainX = nil, gainY = nil,
  clearAfterShift = false, -- a Shift+click linked a quest: clear the box once Shift is let go
  panelDX = -6, panelDY = 0,
  lastSaveSig = nil,
  dragging = false,       -- a Shift+drag is moving the window      -- what the session file last held, to skip identical writes
}
local tasks = {}       -- { { name = "...", done = true/false, daily = true/false, took = secs }, ... }
local newIsDaily = true  -- the "Untick at daily reset" box in Settings
local newTimes = 1       -- how many ticks a new task needs (1-5)
local ALL_DAYS = 127     -- bit 0 = Monday ... bit 6 = Sunday
local newDays = ALL_DAYS -- the weekday buttons in Settings
local newOptional = false
local newQuest = nil     -- list of quest ids a new task is linked to (nil = none)
local knownQuests = {}   -- { { id = n, title = "..." } }, most recent first
local onQuestEvent       -- defined near OnLoad
local QUEST_RESULTS = 5
local shownResults = {}  -- quests in the search list, by row
local lastSearchText = nil
local MAX_TIMES = 5
local editIndex = nil    -- task being renamed in Settings, or nil when adding
local panel               -- the Settings window
local panelShown = false   -- Settings visible to the player
-- Where the Settings window sits: its top-right corner at the task window's top-left.
-- Size scales windows around their centre, which shifts the panel up and over the
-- list, so after opening it the position is measured and nudged into place.
local settingsOpen = false
local currentResetDay -- defined with the daily reset code below
local hovered = false
local tooltip             -- shared tooltip window
local timersDirty = true  -- colours need refreshing (pause state changed)
local lastTimerText = {}  -- skip SetText when a timer's text hasn't changed
local sinceHover = 0
local sinceResetCheck = 0
local sinceTick, sinceSave = 0, 0
local sinceQuest = 0
local sinceSearch = 0
local sessionSecs = 0    -- time played this session (game running only)
local lastTaskMark = 0   -- sessionSecs when a task was last ticked
local daySecs = 0        -- time played since the daily reset (all sessions)
local dayKey = nil       -- which reset-day daySecs belongs to (kept in session.txt)
local clockSecs = 0      -- seconds since the addon loaded, for idle tracking
local lastActivity = 0   -- clockSecs of the last movement, click or cast
local lastPos = nil
local pausedWhy = nil    -- nil, "Away" or "idle"
local buffNames = {}     -- buff_id -> lower-case name, so tooltips are read once
local errorsShown = 0

local function info(text) api.Log:Info("[Taskmaster] " .. tostring(text)) end

local function reportError(where, err)
  if errorsShown >= MAX_ERRORS_SHOWN then return end
  errorsShown = errorsShown + 1
  api.Log:Err("[Taskmaster] " .. tostring(where) .. ": " .. tostring(err))
end

-- Saving ------------------------------------------------------------------------
-- Tasks are saved as one string, one task per line: first character 1/0 = done,
-- second d/- = resets daily, then the seconds it took (may be empty), "|", the name.
-- (One string because it's not confirmed the game's settings file keeps nested
-- tables.) Older versions: format 2 had no time, v1.0 had no daily character.

local function trim(s) return (string.gsub(s or "", "^%s*(.-)%s*$", "%1")) end

local function loadTasks()
  tasks = {}
  local raw = settings.tasks
  if type(raw) ~= "string" then return end
  for line in string.gmatch(raw, "[^\n]+") do
    local flag = string.sub(line, 1, 1)
    local daily, name, took = false, nil, nil
    local times, count = 1, (flag == "1") and 1 or 0
    local days, optional, quest = ALL_DAYS, false, nil
    if settings.taskFormat == 5 then
      -- count, d/-, times, o/-, 3-digit weekday mask, quest id (may be empty), ";",
      -- seconds (may be empty), "|", name
      local c, d, tm, o, dm, q, secs, rest =
        string.match(line, "^(%d)([d-])(%d)([o-])(%d%d%d)([%d,]*);(%d*)|(.*)$")
      if c ~= nil then
        count, daily, times = tonumber(c) or 0, d == "d", tonumber(tm) or 1
        optional, days = o == "o", tonumber(dm) or ALL_DAYS
        for id in string.gmatch(q or "", "%d+") do
          quest = quest or {}
          quest[#quest + 1] = tonumber(id)
        end
        took = tonumber(secs)
        name = trim(rest)
      else
        name = ""
      end
    elseif settings.taskFormat == 4 then
      -- count digit, d/-, times digit, seconds, "|", name
      count = tonumber(flag) or 0
      daily = string.sub(line, 2, 2) == "d"
      times = tonumber(string.sub(line, 3, 3)) or 1
      local secs, rest = string.match(string.sub(line, 4), "^(%d*)|(.*)$")
      took = tonumber(secs)
      name = trim(rest or string.sub(line, 4))
    elseif settings.taskFormat == 3 then
      daily = string.sub(line, 2, 2) == "d"
      local secs, rest = string.match(string.sub(line, 3), "^(%d*)|(.*)$")
      took = tonumber(secs)
      name = trim(rest or string.sub(line, 3))
    elseif settings.taskFormat == 2 then
      daily = string.sub(line, 2, 2) == "d"
      name = trim(string.sub(line, 3))
    else
      name = trim(string.sub(line, 2))
    end
    if name ~= "" and #tasks < MAX_TASKS then
      if times < 1 or times > MAX_TIMES then times = 1 end
      if count > times then count = times end
      local done = count >= times
      if days < 1 or days > ALL_DAYS then days = ALL_DAYS end
      tasks[#tasks + 1] = { name = name, done = done, daily = daily, times = times, count = count,
        took = (count > 0) and took or nil, days = days, optional = optional, quest = quest }
    end
  end
end

local function questIds(list)
  if list == nil then return "" end
  local ids = {}
  for k, id in ipairs(list) do ids[k] = tostring(math.floor(id)) end
  return table.concat(ids, ",")
end

local function saveTasks()
  local parts = {}
  for i, t in ipairs(tasks) do
    local took = ((t.count or 0) > 0 and t.took ~= nil) and tostring(math.floor(t.took)) or ""
    parts[i] = tostring(t.count or 0) .. (t.daily and "d" or "-") .. tostring(t.times or 1)
      .. (t.optional and "o" or "-") .. string.format("%03d", t.days or ALL_DAYS)
      .. questIds(t.quest) .. ";" .. took .. "|" .. t.name
  end
  settings.taskFormat = 5
  settings.tasks = table.concat(parts, "\n")
  api.SaveSettings()
end

-- Sets how many times a task has been done; done = all of them
local function setCount(t, n)
  local times = t.times or 1
  if n < 0 then n = 0 elseif n > times then n = times end
  t.count = n
  t.done = n >= times
  if n == 0 then t.took = nil end
end

-- Weekdays: 0 = Monday ... 6 = Sunday, for the current reset day (midnight ET)
local function todayWeekday()
  local d = currentResetDay()
  if d == nil then return nil end
  return (d + 3) % 7 -- day 0 (1 Jan 1970) was a Thursday
end
local function hasDay(mask, wd) return math.floor((mask or ALL_DAYS) / (2 ^ wd)) % 2 == 1 end
local function isToday(t)
  local wd = todayWeekday()
  if wd == nil then return true end
  return hasDay(t.days, wd)
end

-- Today's tasks: those scheduled for today. With Settings open, every task.
local function shownTasks()
  local list = {}
  for i, t in ipairs(tasks) do
    if settingsOpen or isToday(t) then list[#list + 1] = i end
  end
  return list
end

-- The header count: today's tasks that aren't optional
local function progress()
  local done, total = 0, 0
  for _, t in ipairs(tasks) do
    if isToday(t) and not t.optional then
      total = total + 1
      if t.done then done = done + 1 end
    end
  end
  return done, total
end

-- For the All box: every task in today's list, optional ones included
local function allShownDone()
  local any, all = false, true
  for _, t in ipairs(tasks) do
    if isToday(t) then
      any = true
      if not t.done then all = false end
    end
  end
  return any and all
end

-- When daily tasks untick: "session" (default) = at the start of your first session
-- after the daily reset, so playing through midnight keeps your ticks; "reset" = right
-- at the daily reset (midnight US Eastern), even mid-session.
local function resetMode()
  return settings.resetMode == "session" and "session" or "reset"
end

-- Timers ------------------------------------------------------------------------

local function fmtTime(secs)
  secs = math.max(0, math.floor(secs or 0))
  local h = math.floor(secs / 3600)
  local m = math.floor((secs % 3600) / 60)
  local sec = secs % 60
  if h > 0 then return string.format("%dh %02dm", h, m) end
  return string.format("%dm %02ds", m, sec)
end

local function shortTime(secs)
  secs = math.max(0, math.floor(secs or 0))
  local h = math.floor(secs / 3600)
  local m = math.floor((secs % 3600) / 60)
  if h > 0 then return string.format("%dh%02dm", h, m) end
  if m > 0 then return m .. "m" end
  return secs .. "s"
end

-- PC clock as (days since 1970, seconds into that UTC day), or nil.
-- In AAC GetLocalTime gives unix seconds as a digit string, and the game's Lua numbers
-- are too imprecise to hold a whole unix time (they round to ~128 s steps), so the
-- digits are split into days and seconds without ever making the big number.
local lastClockRaw = nil
local function nowDaySec()
  local ok, t = pcall(function() return api.Time:GetLocalTime() end)
  lastClockRaw = ok and t or nil
  if not ok or t == nil then return nil end
  local digits
  if type(t) == "number" then
    digits = string.format("%.0f", t)
  else
    digits = string.match(tostring(t), "^%s*(%d+)")
  end
  if digits == nil or #digits < 9 then return nil end
  if #digits >= 12 then digits = string.sub(digits, 1, -4) end -- milliseconds
  local days, rem = 0, 0
  for i = 1, #digits do
    rem = rem * 10 + tonumber(string.sub(digits, i, i))
    local q = math.floor(rem / 86400)
    days = days * 10 + q
    rem = rem - q * 86400
  end
  return days, rem
end

local function graceMinutes()
  local g = tonumber(settings.graceMinutes)
  if g == nil or g <= 0 then return DEFAULT_GRACE end
  return g
end

local function idleMinutes()
  local g = tonumber(settings.idleMinutes)
  if g == nil or g < 0 then return DEFAULT_IDLE end
  return g
end

-- Session state lives in its own file, written straight away, so it carries over
-- character switches and crashes no matter how the game keeps addon settings.
-- It sits in the Addon folder itself (Addon/taskmaster_session.txt), not inside
-- Addon/taskmaster/, so replacing the addon's folder for an update doesn't wipe it.
local SESSION_FILE = "taskmaster_session.txt"
local OLD_SESSION_FILES = { "taskmaster/session.txt" }

local function readSessionFile()
  local ok, t = pcall(function() return api.File:Read(SESSION_FILE) end)
  if ok and type(t) == "table" then return t end
  -- Earlier test builds kept it inside the addon folder
  for _, path in ipairs(OLD_SESSION_FILES) do
    ok, t = pcall(function() return api.File:Read(path) end)
    if ok and type(t) == "table" then return t end
  end
  return {}
end

-- Daily quests that can be linked without having seen them first. Each entry lists
-- the quest ids of one daily (some have a version per faction or tier); the names
-- come from the game. Many ids from the DailyAge addon by Notuli (michaelqtz), the
-- rest from the ArcheRage wiki (wiki.archerage.to/na-en/db/quests) and aa-classic.com/database/quests.
local QUEST_GROUPS = {
  {6776}, {6777}, {6778}, {6779}, {7057}, {7058}, {7059}, -- Blue Salt Requests
  {6572}, {9000036}, {9000007}, {9000003}, -- Mistmerrow Basin, Harvest Festival Warriors, Crystalline Bloodbath, A Worthy Foe in Mistmerrow (aa-classic.com)
  {9000011}, {9000012}, -- weekly: Preparing for the Fish Market (Sat), The Crimson Threat (Sun)
  {8242}, {8303}, {8304}, {8305}, {8306}, -- Family Quests (Ironwood Tree, Royal Hive, Golden Sheep, Stonerind Pumpkin, Local Stew)
  {2941}, {2942}, {2943}, {5886}, {5885}, {5142, 5157}, {5143}, {5144}, {7648}, {7649},
  {8602, 8609, 8610, 8611}, {8603, 8612, 8613, 8614}, {8604, 8615, 8616, 8617},
  {8637, 8638, 8639, 8640}, {8605, 8606, 8607, 8608}, {8623, 8624, 8625, 8626},
  {8627, 8628, 8629, 8630}, {8631, 8632, 8633, 8634}, {8641, 8642, 8643, 8644},
  {8618, 8619, 8620, 8621}, {5765}, {6973, 6974, 6975, 6976}, {6791}, {5971}, {5969}, {5970}, {5972},
  {6797}, {6792}, {6793}, {6798}, {7606, 7609}, {7607, 7610}, {7608, 7611}, {7616}, {6095}, {6096},
  {6430}, {6118}, {6119}, {6431}, {6141}, {6142}, {6432}, {6637}, {6638}, {6639}, {6627}, {7327},
  {7328}, {7329}, {7330}, {7619}, {7620}, {7621}, {7622}, {7623}, {7624}, {7625}, {7626}, {7627},
  {7628}, {7629}, {7630}, {7631}, {7632}, {7633}, {7634}, {7635}, {7636}, {7637}, {7638}, {7639},
  {7640}, {7641}, {7642}, {7643}, {7644}, {7645}, {7646}, {7647}, {7650}, {7651}, {7652}, {7653},
  {7654}, {7655}, {5033}, {5879}, {5887}, {5883}, {5884},
}
local questList = nil -- { { id = first id, ids = {...}, title = "..." } }, sorted by title
local questGroupOf = {} -- any id -> its group's ids

-- Quests the game has told us about (accepted, updated or turned in), for linking
local MAX_KNOWN_QUESTS = 30
local function questTitle(id)
  local ok, title = pcall(function() return api.Quest:GetQuestContextMainTitle(id) end)
  if ok and type(title) == "string" and title ~= "" then return title end
  return nil
end
local function rememberQuest(id, title)
  id = tonumber(id)
  if id == nil then return end
  title = title or questTitle(id)
  if title == nil then return end
  for i, q in ipairs(knownQuests) do
    if q.id == id then table.remove(knownQuests, i) break end
  end
  table.insert(knownQuests, 1, { id = id, title = title })
  while #knownQuests > MAX_KNOWN_QUESTS do table.remove(knownQuests) end
  if questList ~= nil and questGroupOf[id] == nil then
    local found = false
    for _, q in ipairs(questList) do if q.id == id then found = true end end
    if not found then
      questList[#questList + 1] = { id = id, ids = { id }, title = title }
      table.sort(questList, function(a, b) return string.lower(a.title) < string.lower(b.title) end)
    end
  end
end
local function loadKnownQuests(raw)
  knownQuests = {}
  if type(raw) ~= "string" then return end
  for line in string.gmatch(raw, "[^\n]+") do
    local id, title = string.match(line, "^(%d+)|(.+)$")
    if id ~= nil then knownQuests[#knownQuests + 1] = { id = tonumber(id), title = title } end
  end
end
local function buildQuestList()
  questList = {}
  local seen = {}
  for _, g in ipairs(QUEST_GROUPS) do
    for _, id in ipairs(g) do questGroupOf[id] = g end
    local title = questTitle(g[1])
    if title ~= nil and not seen[g[1]] then
      seen[g[1]] = true
      questList[#questList + 1] = { id = g[1], ids = g, title = title }
    end
  end
  for _, q in ipairs(knownQuests) do
    if questGroupOf[q.id] == nil and not seen[q.id] then
      seen[q.id] = true
      questList[#questList + 1] = { id = q.id, ids = { q.id }, title = q.title }
    end
  end
  table.sort(questList, function(a, b) return string.lower(a.title) < string.lower(b.title) end)
end

-- Quests to pick from: those whose name contains the text typed in the name box,
-- or all of them when the box is empty or still holds the picked quest's name
local function questChoices(typed, current)
  if questList == nil then buildQuestList() end
  typed = string.lower(trim(typed or ""))
  if typed == "" or (current ~= nil and typed == string.lower(current)) then return questList end
  local out = {}
  for _, q in ipairs(questList) do
    if string.find(string.lower(q.title), typed, 1, true) then out[#out + 1] = q end
  end
  return out
end

-- Repeatable quests (not dailies): the game's IsCompleted stays true forever once
-- you've done them, so for these Taskmaster watches the quest leave your quest log
-- instead and counts that as done for the day. Known ones are listed; others are
-- learned when IsCompleted says done while the quest is still in your log.
K.REPEATABLE = { [6572] = true, [9000036] = true, -- Mistmerrow Basin, Harvest Festival Warriors
  [7576] = true, [7577] = true, [7578] = true, [7579] = true, [7580] = true, [7591] = true } -- Guild: material turn-ins (aa-classic.com marks these Repeatable)
K.isRepeatable = function(id)
  if K.REPEATABLE[id] then return true end
  return string.find("," .. (settings.repeatQuests or "") .. ",", "," .. id .. ",", 1, true) ~= nil
end
K.inLog = function(id)
  local ok, title = pcall(function() return api.Quest:GetActiveQuestTitle(id) end)
  return ok and type(title) == "string" and title ~= ""
end
K.turnedInToday = function(id)
  local today = currentResetDay()
  if today == nil then return false end
  for qid, day in string.gmatch(settings.turnedIn or "", "(%d+):(%d+)") do
    if tonumber(qid) == id and tonumber(day) == today then return true end
  end
  return false
end
K.countsTurnIns = function(t)
  return t.quest ~= nil and #t.quest == 1 and (t.times or 1) > 1 and K.isRepeatable(t.quest[1])
end
K.markTurnedIn = function(id)
  local today = currentResetDay()
  if today == nil then return end
  local keep = {}
  for qid, day in string.gmatch(settings.turnedIn or "", "(%d+):(%d+)") do
    if tonumber(qid) ~= id and tonumber(day) == today then keep[#keep + 1] = qid .. ":" .. day end
  end
  keep[#keep + 1] = id .. ":" .. today
  settings.turnedIn = table.concat(keep, ";")
end
-- Called with the quest checks: notices repeatable quests leaving the log
K.watchRepeatables = function()
  S.wasInLog = S.wasInLog or {}
  for _, t in ipairs(tasks) do
    for _, id in ipairs(t.quest or {}) do
      local inLog = K.inLog(id)
      if inLog and not K.isRepeatable(id) then
        local ok, done = pcall(function() return api.Quest:IsCompleted(id) end)
        if ok and done == true then -- "done" but still in the log: a repeatable
          settings.repeatQuests = ((settings.repeatQuests or "") == "" and "" or (settings.repeatQuests .. ",")) .. id
        end
      end
      if K.isRepeatable(id) and S.wasInLog[id] == true and not inLog then
        K.markTurnedIn(id)
        S.justTurnedIn = S.justTurnedIn or {}
        S.justTurnedIn[#S.justTurnedIn + 1] = id
      end
      S.wasInLog[id] = inLog
    end
  end
end

local function questDone(id)
  if K.isRepeatable(id) then return K.turnedInToday(id) end
  for _, qid in ipairs(questGroupOf[id] or { id }) do
    local ok, isDone = pcall(function() return api.Quest:IsCompleted(qid) end)
    if ok and isDone == true then return true end
  end
  return false
end

local function allQuestsDone(list)
  if list == nil or #list == 0 then return false end
  for _, id in ipairs(list) do
    if not questDone(id) then return false end
  end
  return true
end

local function hasQuest(list, id)
  for _, q in ipairs(list or {}) do
    if q == id or (questGroupOf[q] ~= nil and questGroupOf[q] == questGroupOf[id]) then return true end
  end
  return false
end

local function findQuestByName(name)
  if questList == nil then buildQuestList() end
  local n = string.lower(trim(name or ""))
  for _, q in ipairs(questList) do
    if string.lower(q.title) == n then return q.id end
  end
  return nil
end

local function knownTitle(id)
  if questList ~= nil then
    for _, q in ipairs(questList) do if q.id == id then return q.title end end
  end
  for _, q in ipairs(knownQuests) do if q.id == id then return q.title end end
  return questTitle(id) or ("quest " .. tostring(id))
end

-- Short enough for the Settings window; the tooltip lists them all
local function linkedSummary(list)
  if list == nil or #list == 0 then return "Daily quests: none" end
  local first = knownTitle(list[1])
  local more = #list > 1 and ("  +" .. (#list - 1)) or ""
  local room = 30 - #more
  if #first > room then first = string.sub(first, 1, room - 2) .. ".." end
  return (#list > 1 and "Quests: " or "Quest: ") .. first .. more .. "  (unlink)"
end

local function linkedNames(list)
  local names = {}
  for k, id in ipairs(list or {}) do names[k] = knownTitle(id) end
  return table.concat(names, ", ")
end


local function saveSession()
  local d, sec = nowDaySec()
  local data = {
    daySecs = math.floor(daySecs),
    day = dayKey,
    sessionSecs = math.floor(sessionSecs),
    lastTaskMark = math.floor(lastTaskMark),
    lastSeenDay = d,
    lastSeenSec = sec,
    quests = (function()
      local lines = {}
      for i, q in ipairs(knownQuests) do lines[i] = tostring(q.id) .. "|" .. q.title end
      return table.concat(lines, "\n")
    end)(),
  }
  -- Skip the disk write when nothing changed (e.g. while idle or Away). The
  -- last-seen time only needs to be roughly right, so it counts in minutes here.
  local sig = table.concat({ data.daySecs, tostring(data.day), data.sessionSecs, data.lastTaskMark,
    tostring(d), math.floor((tonumber(sec) or 0) / 60), data.quests }, ",")
  if sig == S.lastSaveSig then return end
  S.lastSaveSig = sig
  local ok, err = pcall(function() api.File:Write(SESSION_FILE, data) end)
  if not ok then
    reportError("session file", err)
  elseif settings.sessionFileOK ~= true then
    settings.sessionFileOK = true
  end
end

local function startNewSession()
  sessionSecs, lastTaskMark = 0, 0
  saveSession()
end

-- On load (login, character switch, reload): carry on the saved session if the game
-- was last seen within the grace period, otherwise start a new one.
local function resumeOrStartSession(file)
  local d, sec = nowDaySec()
  local ld, ls = tonumber(file.lastSeenDay), tonumber(file.lastSeenSec)
  local saved = tonumber(file.sessionSecs)
  if d ~= nil and ld ~= nil and ls ~= nil and saved ~= nil then
    local away = (d - ld) * 86400 + (sec - ls)
    if away >= 0 and away <= graceMinutes() * 60 then
      sessionSecs = saved
      lastTaskMark = math.min(tonumber(file.lastTaskMark) or 0, saved)
      return true
    end
  end
  startNewSession()
  return false
end

-- Away / idle -------------------------------------------------------------------

local function buffName(id)
  if id == nil then return "" end
  if buffNames[id] == nil then
    local name = ""
    pcall(function()
      local tip = api.Ability:GetBuffTooltip(id)
      if type(tip) == "table" and type(tip.name) == "string" then name = tip.name end
    end)
    buffNames[id] = string.lower(name)
  end
  return buffNames[id]
end

local function isAway()
  local ok, away = pcall(function()
    local n = tonumber(api.Unit:UnitBuffCount("player")) or 0
    for i = 1, n do
      local b = api.Unit:UnitBuff("player", i)
      if type(b) == "table" then
        local name = buffName(b.buff_id)
        if string.find(name, "away", 1, true) or string.find(name, "afk", 1, true) then
          return true
        end
      end
    end
    return false
  end)
  return ok and away == true
end

local function markActive() lastActivity = clockSecs end

-- Called once a second: notes movement, then decides whether timers should pause
local function updatePause()
  local okP, x, y, z = pcall(function() return api.Unit:UnitWorldPosition("player") end)
  if okP then
    if type(x) == "table" then x, y, z = x.x or x[1], x.y or x[2], x.z or x[3] end
    if tonumber(x) ~= nil then
      local pos = { tonumber(x), tonumber(y) or 0, tonumber(z) or 0 }
      if lastPos ~= nil then
        -- Only walking counts: height is ignored (bobbing in water, mounts settling)
        -- and so are tiny shifts
        local moved = math.abs(pos[1] - lastPos[1]) + math.abs(pos[2] - lastPos[2])
        if moved > 1.5 then markActive() end
      end
      lastPos = pos
    end
  end
  local before = pausedWhy
  if isAway() then
    pausedWhy = "Away"
  elseif idleMinutes() > 0 and clockSecs - lastActivity >= idleMinutes() * 60 then
    pausedWhy = "idle"
  else
    pausedWhy = nil
  end
  if pausedWhy ~= before then timersDirty = true end
end

-- UI helpers --------------------------------------------------------------------

-- Settings uses the game's own window (light parchment) when it can, so its text
-- gets dark colours; the fallback panel is dark like the main window.
local P = { text = DIM, head = GOLD, link = GOLD, shadow = true }
local NATIVE_P = { text = { 0.33, 0.24, 0.13 }, head = { 0.40, 0.25, 0.05 }, link = { 0.62, 0.36, 0.04 }, shadow = false }

local function setColor(label, c)
  pcall(function() label.style:SetColor(c[1], c[2], c[3], 1) end)
end

local function addLabel(parent, id, x, y, w, h, onClick)
  local label = parent:CreateChildWidget("label", id, 0, true)
  label:AddAnchor("TOPLEFT", parent, x, y)
  label:SetExtent(w, h or 18)
  label.style:SetShadow(true)
  label.style:SetAlign(ALIGN.LEFT)
  ApplyTextColor(label, FONT_COLOR.WHITE)
  if onClick ~= nil then
    label:SetHandler("OnClick", function()
      markActive()
      local ok, err = pcall(onClick)
      if not ok then reportError(id, err) end
    end)
  end
  return label
end

-- Checkbox look for a clickable label: the game's checkbox art (ui/button/check_button.dds,
-- coords as in the Timers addon) at the label's left, text inset past it.
-- Falls back to [x] / [  ] text if the art can't be made.
local CHECK_COORDS = { off = { 0, 0, 18, 17 }, on = { 18, 0, 18, 17 }, part = { 18, 17, 18, 17 } }
local function makeCheckable(label)
  local ok = pcall(function()
    label.boxes = {}
    for key, c in pairs(CHECK_COORDS) do
      local d = label:CreateImageDrawable("ui/button/check_button.dds", "artwork")
      d:SetTexture("ui/button/check_button.dds")
      d:SetCoords(c[1], c[2], c[3], c[4])
      d:SetExtent(16, 15)
      d:AddAnchor("LEFT", label, 0, 0)
      d:Show(false)
      label.boxes[key] = d
    end
  end)
  if not ok then
    label.boxes = nil
    return
  end
  label.inset = pcall(function() label:SetInset(22, 0, 0, 0) end)
end

-- state: true, false or "part". Only touches the widgets when something changed.
local function setCheck(label, state, text)
  local key = (state == "part") and "part" or (state and "on" or "off")
  if label.lastKey == key and label.lastText == text then return end
  label.lastKey, label.lastText = key, text
  if label.boxes ~= nil then
    for k, d in pairs(label.boxes) do
      pcall(function() d:Show(k == key) end)
    end
    label:SetText((label.inset and "" or "      ") .. text)
  else
    local mark = (state == "part") and "[-]" or (state and "[x]" or "[  ]")
    label:SetText(mark .. " " .. text)
  end
end

-- Sounds for the window's buttons. Addons can't play a sound directly, but a window
-- plays its key's open sound when shown and its close sound when hidden. So each
-- action has a hidden 1x1 window that follows it: shown = open sound, hidden = close.
K.soundState = function(slot, key, on)
  if settings == nil or settings.taskSound == false then return end
  pcall(function()
    S.soundSlots = S.soundSlots or {}
    local sw = S.soundSlots[slot]
    if sw == nil then
      sw = api.Interface:CreateEmptyWindow("taskmasterSound" .. slot)
      sw:AddAnchor("TOPLEFT", "UIParent", 0, 0)
      sw:SetExtent(1, 1)
      pcall(function() sw:SetCloseOnEscape(false) end)
      sw:Show(not on) -- silently start in the opposite state
      sw.isOn = not on
      sw:SetSounds(key)
      S.soundSlots[slot] = sw
    end
    if sw.isOn ~= on then
      sw:Show(on)
      sw.isOn = on
    end
  end)
end

-- The game's ESC menu "Addon Options" list, shared between addons (the
-- michaelClient convention from Dress-Up and others)
K.addEscMenuButton = function()
  local configMenu = ADDON:GetContent(UIC.SYSTEM_CONFIG_FRAME)
  if configMenu == nil then return end
  if configMenu.michaelClient == nil then
    local mc = configMenu:CreateChildWidget("label", "michaelClient", 0, true)
    mc:AddAnchor("TOPLEFT", configMenu, -110, 5)
    mc:SetExtent(110, 28)
    mc:SetText("Addon Options")
    configMenu.michaelClient = mc
    mc.addons = {}
    mc.addonCount = 0
    mc.bg = mc:CreateNinePartDrawable("ui/common/tab_list.dds", "background")
    mc.bg:SetTextureInfo("bg_quest")
    mc.bg:SetColor(0, 0, 0, 0.5)
    mc.bg:AddAnchor("TOPLEFT", mc, 0, 0)
    mc.bg:AddAnchor("BOTTOMRIGHT", mc, 0, 0)
    function mc:AddAddon(title, callback)
      self.addonCount = self.addonCount + 1
      if not self.addons[title] then
        local b = self:CreateChildWidget("button", title, 0, true)
        b:SetText(title)
        b:AddAnchor("TOPLEFT", mc, 5, mc.addonCount * 30)
        b:SetExtent(100, 28)
        b:SetHandler("OnClick", function() callback() end)
        b.bg = b:CreateNinePartDrawable("ui/common/tab_list.dds", "background")
        b.bg:SetTextureInfo("bg_quest")
        b.bg:SetColor(0, 0, 0, 0.5)
        b.bg:AddAnchor("TOPLEFT", b, 0, 0)
        b.bg:AddAnchor("BOTTOMRIGHT", b, 0, 0)
        self.addons[title] = b
      end
      mc.bg:RemoveAllAnchors()
      mc.bg:AddAnchor("TOPLEFT", mc, 0, 0)
      mc.bg:AddAnchor("BOTTOMRIGHT", mc, 0, mc.addonCount * 30 + 10)
    end
  end
  local function onReset() pcall(K.resetPosition) end
  configMenu.michaelClient:AddAddon("Taskmaster Reset", onReset)
  -- the list keeps the first button made under a name, even from before a reload:
  -- point it at this load's code
  pcall(function()
    local b = configMenu.michaelClient.addons["Taskmaster Reset"]
    if b ~= nil then b:SetHandler("OnClick", onReset) end
  end)
end

local function onClickSafe(widget, id, fn)
  widget:SetHandler("OnClick", function(_, button)
    markActive()
    local ok, err = pcall(fn, button)
    if not ok then reportError(id, err) end
  end)
end

local function addButton(parent, id, x, y, w, text, onClick)
  local ok, b = pcall(function()
    local button = parent:CreateChildWidget("button", id, 0, true)
    button:AddAnchor("TOPLEFT", parent, x, y)
    api.Interface:ApplyButtonSkin(button, BUTTON_BASIC.DEFAULT)
    button:SetExtent(w, 26) -- after the skin, which sets its own size
    button:SetText(text)
    button:Show(true)
    return button
  end)
  if not ok or b == nil then
    b = addLabel(parent, id, x, y + 3, w, 18)
    b:SetText("[ " .. text .. " ]")
    b.isLabel = true
  end
  onClickSafe(b, id, onClick)
  return b
end

local function setButtonText(b, text)
  pcall(function() b:SetText(b.isLabel and ("[ " .. text .. " ]") or text) end)
end

-- A small button wearing one of the game's skins (remove, reset, arrows...).
-- Falls back to a coloured text label if the skin is missing.
local function iconButton(parent, id, skin, size, onClick, fallbackText, fallbackColor)
  local ok, b = pcall(function()
    if skin == nil then error("skin missing") end
    local button = parent:CreateChildWidget("button", id, 0, true)
    button:AddAnchor("TOPLEFT", parent, 0, 0)
    api.Interface:ApplyButtonSkin(button, skin)
    if size ~= nil then button:SetExtent(size[1], size[2]) end
    button:Show(true)
    return button
  end)
  if not ok or b == nil then
    b = addLabel(parent, id .. "Text", 0, 0, (size and size[1] or 16) + 6, 18)
    b:SetText(fallbackText)
    setColor(b, fallbackColor or GOLD)
  end
  onClickSafe(b, id, onClick)
  return b
end

local function skin(group, key)
  local ok, v = pcall(function() return group[key] end)
  if ok then return v end
  return nil
end

-- Background: dark fill plus a thin gold frame; its opacity comes from settings.
local function createBackground(w)
  w.bgParts = {}
  local ok = pcall(function()
    local fill = w:CreateColorDrawable(0.05, 0.045, 0.035, 0.90, "background")
    fill:AddAnchor("TOPLEFT", w, 0, 0)
    fill:AddAnchor("BOTTOMRIGHT", w, 0, 0)
    w.bgParts[#w.bgParts + 1] = { d = fill, c = { 0.05, 0.045, 0.035 }, a = 0.90 }
    local function line(a1, a2, x1, y1, x2, y2, alpha)
      local l = w:CreateColorDrawable(GOLD[1], GOLD[2], GOLD[3], alpha, "artwork")
      l:AddAnchor(a1, w, x1, y1)
      l:AddAnchor(a2, w, x2, y2)
      w.bgParts[#w.bgParts + 1] = { d = l, c = GOLD, a = alpha }
    end
    line("TOPLEFT", "TOPRIGHT", 0, 0, 0, 3, 0.95)
    line("BOTTOMLEFT", "BOTTOMRIGHT", 0, -1, 0, 0, 0.6)
    line("TOPLEFT", "BOTTOMLEFT", 0, 0, 1, 0, 0.6)
    line("TOPRIGHT", "BOTTOMRIGHT", -1, 0, 0, 0, 0.6)
  end)
  if not ok then
    pcall(function()
      local bg = w:CreateNinePartDrawable(TEXTURE_PATH.HUD, "background")
      bg:SetTextureInfo("bg_quest")
      bg:SetColor(0, 0, 0, 0.85)
      bg:AddAnchor("TOPLEFT", w, 0, 0)
      bg:AddAnchor("BOTTOMRIGHT", w, 0, 0)
      w.bgParts[#w.bgParts + 1] = { d = bg, c = { 0, 0, 0 }, a = 0.85 }
    end)
  end
end

-- Background opacity, 0-100 %. Text always stays fully visible. "Mouse-over" is
-- used while the mouse is over the window or Settings is open (minimum 10 %).
local function pct(key)
  local v = tonumber(settings[key])
  if v == nil then
    if settings.solid == false then return 0 end -- v1.5 and older: Solid / Clear switch
    return 90
  end
  local minV = (key == "hoverOpacity") and 10 or 0
  return math.max(minV, math.min(100, math.floor(v / 10 + 0.5) * 10))
end

local lastBgAlpha = nil
-- Text backing: a dark strip behind each line of text, so it stays readable over
-- bright scenery when the background is see-through. Off / Light / Strong.
local BACKING_LEVELS = { off = 0, light = 0.35, strong = 0.6 }
local function backingKey()
  local k = settings.textBacking
  if BACKING_LEVELS[k] == nil then return "light" end
  return k
end
local function addBacking(w, label)
  pcall(function()
    local d = label:CreateColorDrawable(0, 0, 0, 0, "background")
    d:AddAnchor("TOPLEFT", label, "TOPLEFT", -4, 0)
    d:AddAnchor("BOTTOMRIGHT", label, "BOTTOMLEFT", WIN_W - 16, 0)
    w.backings[#w.backings + 1] = d
  end)
end

local lastBacking = nil
local function applyBackground()
  if win == nil then return end
  local v = ((hovered or settingsOpen) and pct("hoverOpacity") or pct("opacity")) / 100
  -- strips fade out as the background itself gets darker
  local b = math.max(0, BACKING_LEVELS[backingKey()] - v * 0.6)
  if b ~= lastBacking then
    lastBacking = b
    for _, d in ipairs(win.backings or {}) do
      pcall(function() d:SetColor(0, 0, 0, b) end)
    end
  end
  if v == lastBgAlpha then return end
  lastBgAlpha = v
  for _, p in ipairs(win.bgParts) do
    -- each part keeps its own look; v scales it (90 % = the original solid look)
    local a = math.min(1, p.a * v / 0.9)
    pcall(function() p.d:SetColor(p.c[1], p.c[2], p.c[3], a) end)
  end
end

-- Tooltip: a small HUD-styled box (same art as the Timers addon's tooltip)
local function createTooltip(parent, id)
  -- A child of the task window, so windows opened over the task list (like the
  -- inventory) also cover its tooltips. Falls back to a window of its own.
  local okC, t = pcall(function() return parent:CreateChildWidget("emptywidget", id or "taskmasterTooltip", 0, true) end)
  if not okC or t == nil then t = api.Interface:CreateEmptyWindow(id or "taskmasterTooltip") end
  -- solid backing, so the task list under it doesn't show through
  pcall(function()
    local fill = t:CreateColorDrawable(0.04, 0.035, 0.03, 0.97, "background")
    fill:AddAnchor("TOPLEFT", t, 2, 2)
    fill:AddAnchor("BOTTOMRIGHT", t, -2, -2)
  end)
  pcall(function()
    local bg = t:CreateNinePartDrawable(TEXTURE_PATH.HUD, "background")
    bg:AddAnchor("TOPLEFT", t, 0, 0)
    bg:AddAnchor("BOTTOMRIGHT", t, 0, 0)
    bg:SetCoords(733, 169, 14, 15)
    bg:SetInset(7, 7, 6, 7)
  end)
  t.lines = {}
  for i = 1, 16 do
    local l = t:CreateChildWidget("label", "taskmasterTooltipText" .. (i == 1 and "" or i), 0, true)
    l:AddAnchor("TOPLEFT", t, 10, 6 + (i - 1) * 16)
    pcall(function() l:SetAutoResize(true) end)
    l:SetHeight(16)
    l.style:SetAlign(ALIGN.LEFT)
    ApplyTextColor(l, FONT_COLOR.WHITE)
    t.lines[i] = l
  end
  t.text = t.lines[1]
  t:Show(false)
  return t
end

local function showTip(widget, text)
  -- Settings has its own tooltip, so it draws on top of the Settings window
  local tooltip = (S.tipUsePanel and S.panelTip) or tooltip
  if tooltip == nil or text == nil then return end
  pcall(function()
    -- one label per line, so tooltips can list several things
    local parts = {}
    local function add(line) if #parts < #tooltip.lines then parts[#parts + 1] = line end end
    -- long lines wrap at word breaks so they stay inside the window
    local maxChars = 40
    for line in (text .. "\n"):gmatch("(.-)\n") do
      local cur = ""
      for word in line:gmatch("%S+") do
        if cur ~= "" and #cur + 1 + #word > maxChars then
          add(cur)
          cur = word
        else
          cur = (cur == "") and word or (cur .. " " .. word)
        end
      end
      add(cur)
    end
    local w = 0
    for i, l in ipairs(tooltip.lines) do
      local line = parts[i]
      l:Show(line ~= nil)
      if line ~= nil then
        l:SetText(line)
        local ok, lw = pcall(function() return l.style:GetTextWidth(line) end)
        if not (ok and type(lw) == "number" and lw > 0) then lw = tonumber(l:GetWidth()) or (#line * 6) end
        if lw > w then w = lw end
      end
    end
    local h = #parts * 16 + 12
    tooltip:SetExtent(w + 20, h)
    tooltip:RemoveAllAnchors()
    -- above the widget, unless that would go off the top of the screen
    local okY, x, y = pcall(function() return widget:GetEffectiveOffset() end)
    local scale = 1
    pcall(function() scale = tonumber(api.Interface:GetUIScale()) or 1 end)
    -- line up with the widget's right edge instead if it would run off the right of the screen
    local side = "LEFT"
    pcall(function()
      -- screen width and effective offsets are both in screen pixels; the
      -- widget's own pixels-per-unit covers both the UI scale and Size
      local sw = tonumber(api.Interface:GetScreenWidth())
      local ew = tonumber((widget:GetEffectiveExtent()))
      local uw = tonumber(widget:GetWidth())
      local ppu = (ew and uw and uw > 0) and ew / uw or scale
      if okY and type(x) == "number" and sw and sw > 0 and x + (w + 20) * ppu > sw - 4 then side = "RIGHT" end
    end)
    if okY and type(y) == "number" and y < (h + 6) * scale then
      tooltip:AddAnchor("TOP" .. side, widget, "BOTTOM" .. side, 0, 4)
    else
      tooltip:AddAnchor("BOTTOM" .. side, widget, "TOP" .. side, 0, -4)
    end
    tooltip:Show(true)
    pcall(function() tooltip:Raise() end) -- above the task rows
    S.tipOwner = widget
  end)
end

local function hideTip()
  S.tipOwner = nil
  if tooltip ~= nil then pcall(function() tooltip:Show(false) end) end
  if S.panelTip ~= nil then pcall(function() S.panelTip:Show(false) end) end
end

-- Mouse-over: OnEnter / OnLeave on the window and its parts (what the Timers addon
-- uses), with the mouse position vs the window's rectangle as a backup.
-- GetMousePos is in screen pixels, like GetEffectiveOffset / GetEffectiveExtent.
local enteredByEvent = false
-- Added to the title bar tooltips, since Shift+drag works on all of them
local function dragHint()
  return settings.locked == true and "" or "  (Shift+click to drag)"
end

local function hook(widget, tip, partOfMain)
  pcall(function()
    widget:SetHandler("OnEnter", function()
      if partOfMain then enteredByEvent = true; S.claimed = true end
      S.tipUsePanel = not partOfMain and settingsOpen
        and (S.pop == nil or (widget ~= S.pop and widget ~= S.pop.label))
      local text = type(tip) == "function" and tip() or tip
      if text ~= nil then showTip(widget, text) end
    end)
    widget:SetHandler("OnLeave", function()
      if partOfMain then enteredByEvent = false end
      if tip ~= nil then hideTip() end
    end)
  end)
end

local function mouseInside(w)
  local ok, inside = pcall(function()
    local mx, my = api.Input:GetMousePos()
    mx, my = tonumber(mx), tonumber(my)
    if mx == nil or my == nil then return false end
    local x, y, ww, hh
    if w.GetEffectiveOffset ~= nil and w.GetEffectiveExtent ~= nil then
      x, y = w:GetEffectiveOffset()
      ww, hh = w:GetEffectiveExtent()
    else
      local scale = 1
      pcall(function() scale = tonumber(api.Interface:GetUIScale()) or 1 end)
      if scale <= 0 then scale = 1 end
      mx, my = mx / scale, my / scale
      x, y = w:GetOffset()
      ww, hh = w:GetExtent()
    end
    x, y, ww, hh = tonumber(x), tonumber(y), tonumber(ww), tonumber(hh)
    if x == nil or y == nil or ww == nil or hh == nil then return false end
    return mx >= x and mx <= x + ww and my >= y and my <= y + hh
  end)
  return ok and inside == true
end

-- A task row that appears under a resting mouse (e.g. after restoring the window)
-- gets no OnEnter from the game, so task tooltips are also checked by position.
S.pollRowTips = function()
  if win == nil or win.rows == nil then return end
  local found = nil
  -- Only after the game has sent one of our parts a mouse-enter since the mouse
  -- came over the window, so a window covering the list (inventory...) blocks it
  if not mouseInside(win) then S.claimed = false end
  if settings.minimized ~= true and win.curW ~= nil and S.claimed == true then
    -- mouse position in window units, from the window's rectangle on screen
    local ok, rx, ry = pcall(function()
      local mx, my = api.Input:GetMousePos()
      local wx, wy = win:GetEffectiveOffset()
      local ew = win:GetEffectiveExtent()
      mx, my, wx, wy, ew = tonumber(mx), tonumber(my), tonumber(wx), tonumber(wy), tonumber(ew)
      if mx == nil or my == nil or wx == nil or wy == nil or ew == nil or ew <= 0 then return nil end
      local k = ew / win.curW
      return (mx - wx) / k, (my - wy) / k
    end)
    if ok and rx ~= nil then
      for _, row in ipairs(win.rows) do
        local c = row.check
        if row.ti ~= nil and c.shown == true and c.px ~= nil
          and rx >= c.px and rx <= WIN_W - 78 and ry >= c.py and ry < c.py + ROW_H then
          found = row
          break
        end
      end
    end
  end
  if found == S.polledRow then return end
  if found ~= nil then
    local text = found.tipFn()
    S.tipUsePanel = false
    if text ~= nil then showTip(found.check, text) end
  elseif S.polledRow ~= nil and S.tipOwner == S.polledRow.check then
    hideTip()
  end
  S.polledRow = found
end

local function updateHover()
  if win == nil then return end
  pcall(S.pollRowTips)
  -- Nothing to change on hover when both opacities match: skip the work
  if pct("hoverOpacity") == pct("opacity") then return end
  local over = enteredByEvent or mouseInside(win)
  if not over then pcall(function() over = win:IsMouseOver() == true end) end
  if over ~= hovered then
    hovered = over
    applyBackground()
  end
end

local function clearFocus()
  if win ~= nil and win.edit ~= nil then
    pcall(function() win.edit:ClearFocus() end)
  end
  if win ~= nil and win.listEdit ~= nil then
    pcall(function() win.listEdit:ClearFocus() end)
  end
end

-- Drawing -----------------------------------------------------------------------

local function place(widget, x, y, visible)
  if widget == nil then return end
  -- Re-anchor only when the spot changed; Show only when visibility changed
  if widget.px ~= x or widget.py ~= y then
    widget.px, widget.py = x, y
    pcall(function() widget:RemoveAllAnchors() end)
    widget:AddAnchor("TOPLEFT", win, x, y)
  end
  if widget.shown ~= visible then
    widget.shown = visible
    widget:Show(visible)
  end
end

-- Window size, applied only when it changes
local lastScale = nil
local function applyLook()
  local scale = settings.uiScale or 100
  if scale ~= lastScale then
    lastScale = scale
    S.needPlace = true
    pcall(function() win:SetScale(scale / 100) end)
    if panel ~= nil then pcall(function() panel:SetScale(scale / 100) end) end
    if S.pop ~= nil and settings.popScale == nil then pcall(function() S.pop:SetScale(scale / 100) end) end
    S.panelFixTries = 8
  end
end

-- The quest search list under "Daily quest": matches for the name box, while
-- nothing is linked yet (or the name was changed after linking)
local function updateQuestResults(force)
  if win == nil or win.questResults == nil then return end
  if S.clearAfterShift then
    local shift = false
    pcall(function() shift = api.Input:IsShiftKeyDown() == true end)
    if not shift then
      S.clearAfterShift = false
      pcall(function() win.edit:SetText("") end)
    end
  end
  local typed = ""
  pcall(function() typed = win.edit:GetText() or "" end)
  typed = trim(typed)
  if not force and typed == lastSearchText then return end
  lastSearchText = typed
  shownResults = {}
  local total = 0
  if #typed >= 2 and (newQuest == nil or #newQuest < K.MAX_LINKS) then
    local matches = {}
    for _, q in ipairs(questChoices(typed, nil)) do
      if not hasQuest(newQuest, q.id) then matches[#matches + 1] = q end
    end
    total = #matches
    for k = 1, math.min(QUEST_RESULTS, total) do shownResults[k] = matches[k] end
  end
  local searching = #shownResults > 0
  for k = 1, QUEST_RESULTS do
    local q = shownResults[k]
    win.questResults[k]:Show(q ~= nil)
    if q ~= nil then win.questResults[k]:SetText("+ " .. q.title) end
  end
  win.questMore:Show(total > QUEST_RESULTS)
  if total > QUEST_RESULTS then
    win.questMore:SetText("...and " .. (total - QUEST_RESULTS) .. " more, keep typing")
  end
  win.hint1:Show(not searching)
  win.hint2:Show(not searching)
  win.hint3:Show(not searching)
end

-- Width of a text in a label, measured by the game when it can, otherwise estimated
local function textWidth(label, text, perChar)
  local ok, w = pcall(function() return label.style:GetTextWidth(text) end)
  if ok and type(w) == "number" and w > 0 then return w end
  return #text * perChar
end

-- Resizes the window while keeping its top-right corner (where the minimize
-- button is) in the same place on screen. Size scales the window around its
-- centre, so the shift is corrected for that too.
-- Window position ---------------------------------------------------------------
-- The game uses different units for anchor offsets, GetOffset and the screen,
-- and they shift with Size, dragging and logging in. So the position that counts
-- is where the window really is on screen (settings.screenX/Y, its top-left
-- corner as GetEffectiveOffset reports it). To put it somewhere, Taskmaster tries
-- two anchors, sees how far the window moves, and works out the anchor that lands
-- it on the spot. If the game only updates positions between frames, it does the
-- same over a few frames with the window hidden.

local function anchorRaw(x, y)
  win:RemoveAllAnchors()
  win:AddAnchor("TOPLEFT", "UIParent", x, y)
end

local function placeWindowAt(tx, ty)
  local x0, y0 = settings.posX or 0, settings.posY or 0
  anchorRaw(x0, y0)
  local e1x, e1y = win:GetEffectiveOffset()
  anchorRaw(x0 + 100, y0 + 100)
  local e2x, e2y = win:GetEffectiveOffset()
  local gx = (e1x ~= nil and e2x ~= nil) and (e2x - e1x) / 100 or 0
  local gy = (e1y ~= nil and e2y ~= nil) and (e2y - e1y) / 100 or 0
  if gx > 0.05 and gy > 0.05 then
    local ax, ay = x0 + (tx - e1x) / gx, y0 + (ty - e1y) / gy
    anchorRaw(ax, ay)
    settings.posX, settings.posY = ax, ay
    S.placeTries = 0
    pcall(function() win:SetAlpha(1) end)
  else
    -- positions only update between frames: finish in onUpdate, out of sight
    anchorRaw(x0, y0)
    S.placeX, S.placeY, S.placeTries, S.lastAnchor = tx, ty, 8, nil
    pcall(function() win:SetAlpha(0) end)
  end
  settings.screenX, settings.screenY = tx, ty
  api.SaveSettings()
end

-- One step per frame of the slow path above (secant steps from the last two tries)
local function placeStep()
  local ex, ey = win:GetEffectiveOffset()
  local x, y = settings.posX or 0, settings.posY or 0
  if ex == nil or ey == nil then S.placeTries = 0 return end
  local dx, dy = S.placeX - ex, S.placeY - ey
  if math.abs(dx) < 0.5 and math.abs(dy) < 0.5 then S.placeTries = 0 return end
  local gx, gy = S.gainX or 1, S.gainY or 1
  local L = S.lastAnchor
  if L ~= nil and x ~= L.x and ex ~= L.ex then gx = (ex - L.ex) / (x - L.x) end
  if L ~= nil and y ~= L.y and ey ~= L.ey then gy = (ey - L.ey) / (y - L.y) end
  if gx < 0.05 or gx > 20 then gx = 1 end
  if gy < 0.05 or gy > 20 then gy = 1 end
  S.gainX, S.gainY = gx, gy
  S.lastAnchor = { x = x, y = y, ex = ex, ey = ey }
  settings.posX, settings.posY = x + dx / gx, y + dy / gy
  anchorRaw(settings.posX, settings.posY)
end

-- Resizes the window while keeping its top-right corner (where the minimize
-- button is) in the same place on screen
local function setWindowSize(w, h)
  local oldW = win.curW
  local ex, ey, ew
  if oldW ~= nil and oldW ~= w then
    pcall(function()
      ex, ey = win:GetEffectiveOffset()
      ew = win:GetEffectiveExtent()
    end)
  end
  win.curW, win.curH = w, h
  win:SetExtent(w, h)
  if ex ~= nil and ey ~= nil and ew ~= nil and ew > 0 then
    -- the right edge stays where it was; the left edge moves by the scaled change
    pcall(placeWindowAt, ex + ew - ew * w / oldW, ey)
  end
end

local function redraw()
  if win == nil then return end
  local minimized = settings.minimized == true
  local done, count = progress()
  local shown = shownTasks()

  local timersVisible = settings.timersHidden ~= true
  local popout = settings.timersPopout == true -- timers in their own window
  local timersOn = timersVisible and not popout
  if S.pop ~= nil and S.pop.on ~= (timersVisible and popout) then
    S.pop.on = timersVisible and popout
    -- Once shown, the pop-out is parked off screen instead of hidden: showing a
    -- window again replays the game's open animation, which resets its size
    pcall(function()
      if S.pop.on then
        S.pop.place()
        S.pop:SetAlpha(1)
        if not S.pop.everShown then S.pop:Show(true) S.pop.everShown = true end
      elseif S.pop.everShown then
        S.pop:SetAlpha(0)
        S.pop:RemoveAllAnchors()
        S.pop:AddAnchor("TOPLEFT", "UIParent", -5000, -5000)
      else
        S.pop:Show(false)
      end
    end)
    S.pop.rescale = 3 -- the size set before it first shows may not stick: set it again
    lastTimerText.pop = nil
  end
  local compact = timersOn and settings.headerTimers ~= false -- timers live in the title bar
  -- With all three timers in the title bar there's no room for the word
  local three = compact and settings.showDay ~= false and settings.showSession == true
    and settings.showTaskTimer ~= false
  local listWord = "TASKS"
  pcall(function()
    local names = K.listNames()
    if #names > 1 then listWord = string.upper(names[K.activeList()]) end
  end)
  local titleText = ((three or minimized) and "" or (listWord .. "  ")) .. done .. "/" .. count
  -- Compact title bar: drop "TASKS" only if it would actually touch the timers
  if compact and not minimized and not three then
    local head = lastTimerText.head or "0m | 0m"
    local need = textWidth(win.headTimers, head, K.TIMER_CHAR_W) + 8 + textWidth(win.title, titleText, K.TITLE_CHAR_W)
    if need > WIN_W - 58 - (win.clock and 36 or 12) then titleText = done .. "/" .. count end
  end
  win.title:SetText(titleText)
  S.titleText = titleText
  -- Minimized with the timers hidden, the title bar shrinks to fit its text
  -- (about K.TITLE_CHAR_W pixels per character, plus the clock, cog and minimize icons)
  local winW = WIN_W
  if minimized and not timersOn then
    winW = math.min(WIN_W, (win.clock and 36 or 12) + math.ceil(textWidth(win.title, titleText, K.TITLE_CHAR_W)) + 34)
  elseif minimized and compact then
    -- timers + a small gap + the count; regrows when the timer text gets longer
    local head = lastTimerText.head or "0m | 0m"
    winW = math.min(WIN_W, (win.clock and 36 or 12) + math.ceil(textWidth(win.headTimers, head, K.TIMER_CHAR_W))
      + 14 + math.ceil(textWidth(win.title, titleText, K.TITLE_CHAR_W)) + 34)
  end
  if win.headTimers ~= nil then win.headTimers:Show(compact) end
  -- Compact: timers next to the clock, task count on the right by the cog
  -- the cog is hidden while minimized, so the count moves up next to the minimize icon
  -- The title box always starts after the clock (so it never covers the clock's
  -- click area); in compact mode it reaches to the cog and the count sits right-aligned
  local titleX = win.clock and 36 or 12
  local titleW = compact and math.max(20, winW - (minimized and 36 or 58) - titleX) or 150
  if win.cog ~= nil and win.cog.cogShown ~= (not minimized) then
    win.cog.cogShown = not minimized
    pcall(function() win.cog:Show(not minimized) end)
  end
  if win.title.px ~= titleX or win.title.pw ~= titleW then
    win.title.px, win.title.pw = titleX, titleW
    pcall(function()
      win.title:RemoveAllAnchors()
      win.title:AddAnchor("TOPLEFT", win, titleX, 10)
      win.title:SetExtent(titleW, 18)
      win.title.style:SetAlign(compact and ALIGN.RIGHT or ALIGN.LEFT)
    end)
  end
  if win.clock ~= nil then pcall(function() win.clock:SetAlpha(timersVisible and 1 or 0.35) end) end
  setColor(win.title, GOLD)
  if win.minIcon ~= nil then
    pcall(function()
      win.minIcon:Show(not minimized)
      win.maxIcon:Show(minimized)
    end)
  else
    pcall(function() win.minButton:SetText(minimized and "[+]" or "[-]") end)
  end

  -- Progress bar under the title
  pcall(function()
    local full = winW - 24
    win.barTrack:SetExtent(full, 3)
    win.barTrack:Show(count > 0)
    win.barFill:Show(count > 0 and done > 0)
    if count > 0 and done > 0 then
      win.barFill:SetExtent(math.max(1, math.floor(full * done / count)), 3)
      local c = (done == count) and DONE or GOLD
      win.barFill:SetColor(c[1], c[2], c[3], 0.95)
    end
  end)

  -- Timer lines: hidden with the clock icon (also works while minimized), or moved
  -- into the title bar
  local rowsOn = timersOn and not compact
  local showDay = rowsOn and settings.showDay ~= false
  local showSession = rowsOn and settings.showSession == true
  local showTask = rowsOn and settings.showTaskTimer ~= false
  local y = LIST_TOP
  place(win.dayName, 12, y, showDay)
  place(win.dayLabel, VALUE_X, y, showDay)
  if showDay then y = y + TIMER_ROW_H end
  place(win.sessionName, 12, y, showSession)
  place(win.sessionLabel, VALUE_X, y, showSession)
  place(win.sessionRestart, WIN_W - 30, y, showSession)
  if showSession then y = y + TIMER_ROW_H end
  place(win.taskName, 12, y, showTask)
  place(win.taskLabel, VALUE_X, y, showTask)
  if showTask then y = y + TIMER_ROW_H end
  local anyTimer = showDay or showSession or showTask
  local timersBottom = y

  -- Divider between the timers and the list
  local showList = not minimized
  place(win.divider, 12, y + 3, anyTimer and showList)
  if anyTimer and showList then y = y + 10 end

  -- "All" checkbox above the list
  local nShown = #shown
  place(win.allBox, 12, y, showList and nShown > 0)
  if nShown > 0 then
    local allDone = allShownDone()
    local anyDone = false
    for _, i in ipairs(shown) do if (tasks[i].count or 0) > 0 then anyDone = true end end
    setCheck(win.allBox, allDone or (anyDone and "part"), "All")
    setColor(win.allBox, allDone and FADED or GOLD)
    if showList then y = y + ROW_H end
  end

  local editing = settingsOpen
  local wd = todayWeekday()
  local DAY_LETTERS = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
  for slot = 1, MAX_TASKS do
    local row = win.rows[slot]
    local i = shown[slot]
    row.ti = i
    local t = i and tasks[i] or nil
    if row.hitDing ~= nil then
      -- ding only when the next click finishes the task
      local ding = t ~= nil and not editing and not t.done and settings.taskSound ~= false
        and (t.count or 0) + 1 >= (t.times or 1)
      if row.dingOn ~= ding then
        row.dingOn = ding
        pcall(function()
          row.hitDing:Show(ding)
          row.hitQuiet:Show(not ding)
        end)
      end
    end
    local visible = showList and t ~= nil
    local ry = y + (slot - 1) * ROW_H
    place(row.check, 12, ry, visible)
    place(row.took, WIN_W - 64, ry, visible and not editing and t.took ~= nil and (t.count or 0) > 0)
    place(row.up, WIN_W - 70, ry + 1, visible and editing)
    place(row.down, WIN_W - 50, ry + 1, visible and editing)
    place(row.remove, WIN_W - 28, ry + 1, visible and editing)
    if t ~= nil then
      local times = t.times or 1
      local label = t.name
      if times > 1 then
        label = label .. "  " .. (t.count or 0) .. "/" .. times
      elseif not t.done and t.quest ~= nil and #t.quest > 1 and (t.questsDone or 0) > 0 then
        label = label .. "  " .. math.floor((t.questsDone or 0) * 100 / #t.quest + 0.5) .. "%"
      end
      if editing then
        local tags = {}
        if t.daily then tags[#tags + 1] = "daily" end
        if t.optional then tags[#tags + 1] = "optional" end
        if t.quest ~= nil then tags[#tags + 1] = "quest" end
        if (t.days or ALL_DAYS) ~= ALL_DAYS then
          local ds = {}
          for d = 0, 6 do if hasDay(t.days, d) then ds[#ds + 1] = DAY_LETTERS[d + 1] end end
          tags[#tags + 1] = table.concat(ds, " ")
        end
        if #tags > 0 then label = label .. "  (" .. table.concat(tags, ", ") .. ")" end
      end
      setCheck(row.check, t.done or (((t.count or 0) > 0 or (not t.done and (t.questsDone or 0) > 0)) and "part"), label)
      local c = (editing and editIndex == i) and GOLD
        or (t.done and FADED or (t.optional and DIM or BRIGHT))
      if editing and wd ~= nil and not hasDay(t.days, wd) and editIndex ~= i then c = FADED end
      setColor(row.check, c)
      if t.took ~= nil and (t.count or 0) > 0 then row.took:SetText(shortTime(t.took)) end
    end
  end
  place(win.empty, 12, y, showList and nShown == 0)
  if nShown == 0 then
    win.empty:SetText(#tasks == 0 and "No tasks yet. Click the cog to add some."
      or "Nothing scheduled for today.")
  end
  if showList then y = y + math.max(nShown, 1) * ROW_H end

  if minimized then
    setWindowSize(winW, anyTimer and (timersBottom + BOTTOM_PAD) or HEADER_H)
  else
    setWindowSize(WIN_W, y + BOTTOM_PAD)
  end

  -- Settings window
  if panel ~= nil then
    if panelShown ~= settingsOpen then
      panelShown = settingsOpen
      local scale = (settings.uiScale or 100) / 100
      if settingsOpen and S.panelLive then
        -- Still open from before, just parked out of sight: bring it back. Showing the
        -- game's window again would replay its opening animation at 100% size.
        pcall(function() panel:SetScale(scale) end)
        pcall(function()
          panel:RemoveAllAnchors()
          panel:AddAnchor("TOPRIGHT", win, "TOPLEFT", S.panelDX, S.panelDY)
        end)
        pcall(function() panel:SetAlpha(1) end)
        pcall(function() panel:SetCloseOnEscape(true) end)
        S.panelFixTries = 8
      elseif settingsOpen then
        pcall(function() panel:SetScale(scale) end)
        panel:Show(true)
        S.panelLive = true
        pcall(function() panel:SetStartAnimation(false, false) end)
        -- the game's window can reset its Size as it opens, so keep applying it
        pcall(function() panel:SetScale(scale) end)
        S.panelScaleMs = K.PANEL_SCALE_MS
        S.panelFixTries = 8
      elseif S.panelLive and S.panelNative then
        -- Closing from the cog: park it invisibly off screen instead of hiding it,
        -- and let Esc go to the game again
        pcall(function() panel:SetAlpha(0) end)
        pcall(function() panel:SetCloseOnEscape(false) end)
        pcall(function()
          panel:RemoveAllAnchors()
          panel:AddAnchor("TOPLEFT", "UIParent", -5000, -5000)
        end)
      else
        panel:Show(false)
        S.panelLive = false
      end
    end
    if settingsOpen then
      local names, a = K.listNames(), K.activeList()
      win.listName:SetText(names[a] .. (#names > 1 and ("  (" .. a .. "/" .. #names .. ")") or ""))
      -- greyed out when they'd do nothing
      local function enable(b, on)
        if b.isLabel then setColor(b, on and P.link or { 0.55, 0.52, 0.48 })
        else pcall(function() b:Enable(on) end) end
      end
      enable(win.listPrev, #names > 1)
      enable(win.listNext, #names > 1)
      enable(win.listNew, #names < K.MAX_LISTS)
      enable(win.listRename, true)
      setButtonText(win.listRename, S.renaming and "Save" or "Rename")
      if win.listEdit ~= nil then
        if not S.renaming then pcall(function() win.listEdit:ClearFocus() end) end
        pcall(function() win.listEdit:Show(S.renaming == true) end)
      end
      win.listName:Show(not S.renaming)
      enable(win.listDelete, #names > 1)
      setButtonText(win.listDelete, S.confirmDelete and "Sure?" or "Delete")
      setCheck(win.showDayBox, settings.showDay ~= false, "Today")
      setCheck(win.showSessionBox, settings.showSession == true, "Session")
      setCheck(win.showTaskBox, settings.showTaskTimer ~= false, "Since last task")
      setCheck(win.headTimersBox, settings.headerTimers ~= false, "Show in the title bar (saves space)")
      setCheck(win.popBox, settings.timersPopout == true, "Pop out into their own window")
      win.graceBox:SetText("Disconnect grace period: " .. graceMinutes() .. "m")
      win.idleBox:SetText("Idle pause: " .. (idleMinutes() > 0 and (idleMinutes() .. "m") or "off"))
      setCheck(win.dailyBox, newIsDaily, "Untick at daily reset (midnight ET)")
      win.timesBox:SetText("Repeat: " .. (newTimes == 1 and "once" or (newTimes .. "x")))
      setCheck(win.modeReset, resetMode() == "reset", "Right at reset")
      setCheck(win.modeLogin, resetMode() == "session", "Next login")
      setCheck(win.lockBox, settings.locked == true, "Lock position")
      setCheck(win.soundBox, settings.taskSound ~= false, "Sounds")
      setCheck(win.optionalBox, newOptional, "Optional (not counted in the total)")
      for d = 0, 6 do
        -- none lit = every day; light the days to pick
        setColor(win.dayToggles[d + 1], (newDays ~= ALL_DAYS and hasDay(newDays, d)) and P.link or { 0.55, 0.52, 0.48 })
      end
      win.questBox:SetText(linkedSummary(newQuest))
      updateQuestResults(true)
      if editIndex ~= nil and tasks[editIndex] ~= nil then
        win.addHint:SetText("Edit (click the task again to cancel)")
        setButtonText(win.addButton, "Save")
      else
        win.addHint:SetText("Add a task")
        setButtonText(win.addButton, "Add")
      end
      win.sizeBox:SetText("Size: " .. (settings.uiScale or 100) .. "%")
      local bk = backingKey()
      win.backingBox:SetText("Text backing: " .. (bk == "off" and "off" or bk == "light" and "light" or "strong"))
      for _, sl in ipairs(win.sliders) do
        local v = pct(sl.key)
        if sl.lastV ~= v then
          sl.lastV = v
          for i, seg in ipairs(sl.segs) do
            pcall(function()
              if i * 10 <= v and v > 0 then seg:SetColor(GOLD[1], GOLD[2], GOLD[3], 0.95)
              else seg:SetColor(0.25, 0.23, 0.20, 0.9) end
            end)
          end
          sl.value:SetText(v .. "%")
        end
      end
    end
  end
  applyBackground()
  applyLook()
end

-- Actions -----------------------------------------------------------------------

local function cancelEdit()
  editIndex = nil
  newIsDaily = true -- new tasks are daily unless you untick it
  newTimes, newDays, newOptional, newQuest = 1, ALL_DAYS, false, nil
  pcall(function() win.edit:SetText("") end)
end

local function submitTask()
  local text = ""
  pcall(function() text = win.edit:GetText() or "" end)
  text = trim(string.gsub(text, "[\r\n]", " "))
  if text == "" and newQuest ~= nil then text = knownTitle(newQuest[1]) end -- no name: use the quest's
  if text == "" then return end
  if #text > MAX_NAME then text = string.sub(text, 1, MAX_NAME) end
  if editIndex == nil and newQuest == nil then -- named like a daily quest
    local id = findQuestByName(text)
    if id ~= nil then newQuest = { id } end
  end
  if editIndex ~= nil and tasks[editIndex] ~= nil then
    local t = tasks[editIndex]
    t.name = text
    t.daily = newIsDaily
    t.times = newTimes
    t.days, t.optional, t.quest = newDays, newOptional, newQuest
    setCount(t, t.count or 0)
    cancelEdit()
  else
    if #tasks >= MAX_TASKS then
      info("The list is full (" .. MAX_TASKS .. " tasks). Remove one first.")
      return
    end
    tasks[#tasks + 1] = { name = text, done = false, daily = newIsDaily, times = newTimes, count = 0,
      days = newDays, optional = newOptional, quest = newQuest }
    cancelEdit()
  end
  saveTasks()
  redraw()
end

-- Daily reset ---------------------------------------------------------------------
-- A "reset day" number that goes up by one at each reset, from nowDaySec().

local function jdn(y, m, d)
  local a = math.floor((14 - m) / 12)
  local yy = y + 4800 - a
  local mm = m + 12 * a - 3
  return d + math.floor((153 * mm + 2) / 5) + 365 * yy
    + math.floor(yy / 4) - math.floor(yy / 100) + math.floor(yy / 400) - 32045
end

-- Optional override: set resetHourUTC (0-23) in the settings to use a fixed UTC hour
local function resetHourOverride()
  local h = tonumber(settings.resetHourUTC)
  if h == nil or h < 0 or h > 23 then return nil end
  return math.floor(h)
end

-- Days since 1970-01-01 for a date (pure integer math, no os.time in the sandbox)
local function daysFromCivil(y, m, d)
  return jdn(y, m, d) - 2440588
end

-- Hours US Eastern is behind UTC at this moment: 4 in daylight saving, else 5.
-- Daylight saving runs from the 2nd Sunday of March 2:00 EST (07:00 UTC) to the
-- 1st Sunday of November 2:00 EDT (06:00 UTC).
local function easternOffsetHours(days, sec)
  local y = 1970 + math.floor(days / 365.2425)
  if daysFromCivil(y, 1, 1) > days then y = y - 1 end
  if daysFromCivil(y + 1, 1, 1) <= days then y = y + 1 end
  local function nthSunday(month, n)
    local first = daysFromCivil(y, month, 1)
    local weekday = (first + 4) % 7 -- 0 = Sunday; 1970-01-01 was a Thursday
    return first + ((7 - weekday) % 7) + (n - 1) * 7
  end
  local startDay, endDay = nthSunday(3, 2), nthSunday(11, 1)
  local afterStart = days > startDay or (days == startDay and sec >= 7 * 3600)
  local beforeEnd = days < endDay or (days == endDay and sec < 6 * 3600)
  if afterStart and beforeEnd then return 4 end
  return 5
end

currentResetDay = function()
  local days, sec = nowDaySec()
  if days == nil then return nil end
  -- Midnight US Eastern (or the UTC hour override): shift, then take the day
  local shift = resetHourOverride() or easternOffsetHours(days, sec)
  if sec < shift * 3600 then return days - 1 end
  return days
end

local function untickDaily()
  local n = 0
  for _, t in ipairs(tasks) do
    if t.daily and (t.count or 0) > 0 then
      setCount(t, 0)
      n = n + 1
    end
  end
  if n > 0 then
    info("Daily reset: unticked " .. n .. " daily task" .. (n == 1 and "" or "s") .. ".")
    saveTasks()
    redraw()
  end
end

-- Task lists ----------------------------------------------------------------------
-- The list in use lives in settings.tasks as always. The others are kept as
-- settings.tasksList<n> (same format), with the reset day they were put away on,
-- so a list picked up after a daily reset has its daily tasks unticked.
K.MAX_LISTS = 6
K.listNames = function()
  local names = {}
  for line in string.gmatch(settings.listNames or "", "[^\n]+") do names[#names + 1] = line end
  if #names == 0 then names[1] = "Main" end
  return names
end
K.activeList = function()
  local n = #K.listNames()
  local a = tonumber(settings.activeList) or 1
  if a < 1 or a > n then a = 1 end
  return a
end
K.saveNames = function(names) settings.listNames = table.concat(names, "\n") end
K.startRename = function()
  if win == nil or win.listEdit == nil then return end
  S.renaming = true
  pcall(function() win.listEdit:SetText(K.listNames()[K.activeList()]) end)
  redraw()
  pcall(function() win.listEdit:SetFocus() end)
end
K.switchList = function(i)
  S.confirmDelete = false
  if S.renaming then
    S.renaming = false
    pcall(function() win.listEdit:ClearFocus() end)
  end
  local names, a = K.listNames(), K.activeList()
  if i < 1 or i > #names or i == a then return end
  pcall(cancelEdit)
  saveTasks()
  settings["tasksList" .. a] = settings.tasks
  settings["listDay" .. a] = currentResetDay()
  settings.tasks = settings["tasksList" .. i] or ""
  settings.taskFormat = 5
  settings["tasksList" .. i] = nil
  settings.activeList = i
  loadTasks()
  local day, today = tonumber(settings["listDay" .. i]), currentResetDay()
  if day ~= nil and today ~= nil and today > day then untickDaily() end
  saveTasks()
  redraw()
end
K.newList = function(name)
  local names = K.listNames()
  if #names >= K.MAX_LISTS then info("You can have up to " .. K.MAX_LISTS .. " lists.") return end
  names[#names + 1] = name or ("List " .. (#names + 1))
  K.saveNames(names)
  settings["tasksList" .. #names] = ""
  K.switchList(#names)
end
K.renameList = function(name)
  if name == nil or name == "" then return end
  local names = K.listNames()
  names[K.activeList()] = name
  K.saveNames(names)
  api.SaveSettings()
  redraw()
end
K.deleteList = function()
  local names, a = K.listNames(), K.activeList()
  if #names <= 1 then return end
  -- move to a neighbour first, then close the gap in the stored lists
  local to = (a < #names) and a + 1 or a - 1
  K.switchList(to)
  local n = #names
  for j = a, n - 1 do
    settings["tasksList" .. j] = settings["tasksList" .. (j + 1)]
    settings["listDay" .. j] = settings["listDay" .. (j + 1)]
  end
  settings["tasksList" .. n], settings["listDay" .. n] = nil, nil
  table.remove(names, a)
  K.saveNames(names)
  settings.activeList = (to > a) and to - 1 or to
  api.SaveSettings()
  redraw()
end

-- New session started: catch up on a daily reset that happened since the last one
local function applyPendingReset()
  if settings.resetPending == true then
    settings.resetPending = false
    untickDaily()
    api.SaveSettings()
  end
end

local function checkReset()
  local today = currentResetDay()
  if today == nil then return end
  local last = tonumber(settings.lastResetDay)
  if last ~= nil and today > last then
    if resetMode() == "reset" then
      untickDaily()
    else
      settings.resetPending = true
    end
  end
  -- The Today total follows its own day marker in session.txt (shared by all your
  -- characters), not the settings, so switching characters never zeroes it.
  if dayKey ~= today then
    if dayKey ~= nil then daySecs = 0 end -- new day: the daily total starts again
    dayKey = today
    saveSession()
  end
  if last == nil or today ~= last then
    settings.lastResetDay = today
    saveTasks()
    saveSession()
  end
end

local function updateTimers()
  if win == nil then return end
  local paused = pausedWhy ~= nil and ("  (" .. pausedWhy .. ")") or ""
  local function set(label, key, text)
    if lastTimerText[key] ~= text then
      lastTimerText[key] = text
      label:SetText(text)
    end
  end
  local popOn = S.pop ~= nil and S.pop.on == true
  if (settings.headerTimers ~= false and win.headTimers ~= nil) or popOn then
    local parts = {}
    if settings.showDay ~= false then parts[#parts + 1] = shortTime(daySecs) end
    if settings.showSession == true then parts[#parts + 1] = shortTime(sessionSecs) end
    if settings.showTaskTimer ~= false then parts[#parts + 1] = shortTime(sessionSecs - lastTaskMark) end
    local text = table.concat(parts, " | ")
    if popOn then
      if (S.pop.rescale or 0) > 0 then
        S.pop.rescale = S.pop.rescale - 1
        pcall(function() S.pop:SetScale((settings.popScale or settings.uiScale or 100) / 100) end)
      end
      if text == "" then text = "-" end
      local before = lastTimerText.pop
      set(S.pop.label, "pop", text)
      if before == nil or #before ~= #text then
        local tw = math.ceil(textWidth(S.pop.label, text, K.TIMER_CHAR_W))
        pcall(function()
          S.pop.label:SetExtent(tw + 4, 18)
          S.pop:SetExtent(tw + 24, 28)
        end)
      end
    elseif win.headTimers ~= nil then
      -- Long timers: tighten the text so it doesn't run into the task count
      -- (7h11m | 1h02m -> 7h11 | 1h02 -> 7h11|1h02)
      local room = WIN_W - 58 - (win.clock and 36 or 12) - 10
        - textWidth(win.title, S.titleText or "0/0", K.TITLE_CHAR_W)
      if textWidth(win.headTimers, text, K.TIMER_CHAR_W) > room then
        for k, part in ipairs(parts) do parts[k] = part:gsub("^(%d+h%d%d)m$", "%1") end
        text = table.concat(parts, " | ")
        if textWidth(win.headTimers, text, K.TIMER_CHAR_W) > room then text = table.concat(parts, "|") end
      end
      local before = lastTimerText.head
      set(win.headTimers, "head", text)
      if before == nil or #before ~= #lastTimerText.head then redraw() end
    end
  end
  if settings.showDay ~= false then set(win.dayLabel, "day", fmtTime(daySecs) .. paused) end
  if settings.showSession == true then set(win.sessionLabel, "session", fmtTime(sessionSecs) .. paused) end
  if settings.showTaskTimer ~= false then
    set(win.taskLabel, "task", fmtTime(sessionSecs - lastTaskMark) .. paused)
  end
  if timersDirty then
    timersDirty = false
    local c = pausedWhy ~= nil and RED or BRIGHT
    setColor(win.dayLabel, c)
    setColor(win.sessionLabel, c)
    setColor(win.taskLabel, c)
    if win.headTimers ~= nil then setColor(win.headTimers, c) end
    if S.pop ~= nil then setColor(S.pop.label, c) end
  end
end

local function restartSession()
  startNewSession()
  applyPendingReset()
  info("Session timer restarted.")
  updateTimers()
end

local function cycleGrace()
  local cur, nextG = graceMinutes(), GRACE_CHOICES[1]
  for i, g in ipairs(GRACE_CHOICES) do
    if g == cur then nextG = GRACE_CHOICES[i + 1] or GRACE_CHOICES[1] end
  end
  settings.graceMinutes = nextG
  api.SaveSettings()
  redraw()
end

local function cycleIdle()
  local cur, nextI = idleMinutes(), IDLE_CHOICES[1]
  for i, g in ipairs(IDLE_CHOICES) do
    if g == cur then nextI = IDLE_CHOICES[i + 1] or IDLE_CHOICES[1] end
  end
  settings.idleMinutes = nextI
  api.SaveSettings()
  markActive()
  redraw()
end

-- Settings that default to on (nil counts as on)
local function toggleOnByDefault(key)
  settings[key] = settings[key] == false
  api.SaveSettings()
  lastTimerText = {}
  timersDirty = true
  redraw()
  updateTimers()
end

-- Settings that default to off
local function toggleOffByDefault(key)
  settings[key] = not (settings[key] == true)
  api.SaveSettings()
  lastTimerText = {}
  timersDirty = true
  redraw()
  updateTimers()
end

-- Records how long a tick took (time since the previous tick or session start)
local function markTook(t)
  if (t.count or 0) > 0 then
    t.took = sessionSecs - lastTaskMark
    lastTaskMark = sessionSecs
    saveSession()
    updateTimers()
  else
    t.took = nil
  end
end

local function clickTask(i)
  local t = tasks[i]
  if t == nil then return end
  if settingsOpen then
    -- In Settings a click picks the task for renaming (again = cancel)
    if editIndex == i then
      cancelEdit()
    else
      editIndex = i
      newIsDaily = t.daily == true
      newTimes = t.times or 1
      newDays, newOptional = t.days or ALL_DAYS, t.optional == true
      newQuest = nil
      for _, id in ipairs(t.quest or {}) do newQuest = newQuest or {}; newQuest[#newQuest + 1] = id end
      pcall(function() win.edit:SetText(t.name) end)
    end
    redraw()
    return
  end
  -- Each click counts one more time; clicking a finished task starts it over
  if t.done then setCount(t, 0) else setCount(t, (t.count or 0) + 1) end
  markTook(t)
  saveTasks()
  redraw()
end

-- Linked daily quests: tick the task once the game says the quest is done today
-- A task without a link counts any known quest whose name starts with the task's
-- name: "Family Quest" covers "Family Quest: Local Stew", "...: Pumpkins" and so on.
local function prefixQuestDone(name)
  local n = string.lower(trim(name or ""))
  if #n < 4 then return false end
  if questList == nil then pcall(buildQuestList) end
  for _, list in ipairs({ questList or {}, knownQuests }) do
  for _, q in ipairs(list) do
    local title = string.lower(q.title)
    if title ~= n and string.sub(title, 1, #n) == n then
      local nextChar = string.sub(title, #n + 1, #n + 1)
      if nextChar == ":" and questDone(q.id) then return true end
    end
  end
  end
  return false
end

local function checkQuests()
  pcall(K.watchRepeatables)
  local changed = false
  -- A task linked to one repeatable quest and set to repeat counts one per turn-in
  for _, id in ipairs(S.justTurnedIn or {}) do
    for _, t in ipairs(tasks) do
      if not t.done and K.countsTurnIns(t) and t.quest[1] == id then
        setCount(t, (t.count or 0) + 1)
        if t.done then markTook(t) end
        changed = true
      end
    end
  end
  S.justTurnedIn = nil
  for _, t in ipairs(tasks) do
    -- progress through a task's linked quests, shown as 1/3 next to its name
    if not t.done and t.quest ~= nil and #t.quest > 1 then
      local n = 0
      for _, id in ipairs(t.quest) do if questDone(id) then n = n + 1 end end
      if n ~= t.questsDone then
        t.questsDone = n
        changed = true
      end
    end
    if not t.done and not K.countsTurnIns(t) and ((t.quest ~= nil and allQuestsDone(t.quest))
        or (t.quest == nil and prefixQuestDone(t.name))) then
      do
        setCount(t, t.times or 1)
        markTook(t)
        changed = true
      end
    end
  end
  if changed then
    saveTasks()
    redraw()
  end
end

local function moveTask(i, d)
  local j = i + d
  if tasks[i] == nil or tasks[j] == nil then return end
  tasks[i], tasks[j] = tasks[j], tasks[i]
  if editIndex == i then editIndex = j elseif editIndex == j then editIndex = i end
  saveTasks()
  redraw()
end

local function removeTask(i)
  if tasks[i] == nil then return end
  table.remove(tasks, i)
  if editIndex == i then
    cancelEdit()
  elseif editIndex ~= nil and editIndex > i then
    editIndex = editIndex - 1
  end
  saveTasks()
  redraw()
end

local function setAll(done)
  for _, t in ipairs(tasks) do
    if isToday(t) then setCount(t, done and (t.times or 1) or 0) end
  end
  saveTasks()
  redraw()
end

local function closeSettings()
  if not settingsOpen then return end
  clearFocus() -- hiding an edit box that has focus can hang the client
  hideTip()
  settingsOpen = false
  S.renaming = false
  K.soundState("Settings", "config", false)
  cancelEdit()
  redraw()
end

local function toggleSettings()
  if settingsOpen then
    closeSettings()
    return
  end
  settingsOpen = true
  K.soundState("Settings", "config", true)
  S.panelFixTries = 8
  if editIndex == nil then
    newIsDaily, newTimes, newDays, newOptional, newQuest = true, 1, ALL_DAYS, false, nil
  end
  if settings.minimized == true then settings.minimized = false end
  redraw()
end

local function toggleTimers(button)
  -- Right-click: pop the timers out into their own window, or back
  if button == "RightButton" then
    settings.timersPopout = not (settings.timersPopout == true)
    settings.timersHidden = false
    K.soundState("Pop", "submenu", settings.timersPopout)
    api.SaveSettings()
    redraw()
    return
  end
  settings.timersHidden = not (settings.timersHidden == true)
  K.soundState("Timers", "submenu", not settings.timersHidden)
  api.SaveSettings()
  redraw()
end

local function toggleMinimized()
  closeSettings()
  settings.minimized = not (settings.minimized == true)
  K.soundState("Min", "achievement", not settings.minimized)
  api.SaveSettings()
  redraw()
end

-- Window ------------------------------------------------------------------------

local function enableDrag(handle, w, onStop)
  handle:EnableDrag(true)
  handle:SetHandler("OnDragStart", function()
    if settings.locked == true then return end
    -- Shift must be held, so clicking tasks or icons never moves the window by accident
    local shift = false
    pcall(function() shift = api.Input:IsShiftKeyDown() == true end)
    if not shift then return end
    S.dragging = true
    w:StartMoving()
    api.Cursor:ClearCursor()
    api.Cursor:SetCursorImage(CURSOR_PATH.MOVE, 0, 0)
  end)
  handle:SetHandler("OnDragStop", function()
    if settings.locked == true or not S.dragging then return end
    S.dragging = false
    w:StopMovingOrSizing()
    api.Cursor:ClearCursor()
    if onStop ~= nil then onStop() api.SaveSettings() return end
    local ok, x, y = pcall(function() return w:GetOffset() end)
    if ok and x ~= nil then settings.posX, settings.posY = x, y end
    local ok2, sx, sy = pcall(function() return w:GetEffectiveOffset() end)
    if ok2 and sx ~= nil then settings.screenX, settings.screenY = sx, sy end
    api.SaveSettings()
  end)
end

local function createEdit(parent, id, width, guide, onEnter)
  local edit
  pcall(function()
    if W_CTRL ~= nil and W_CTRL.CreateEdit ~= nil then
      edit = W_CTRL.CreateEdit(id, parent)
    else
      edit = api.Interface:CreateWidget("edit", id, parent)
    end
  end)
  if edit == nil then return nil end
  pcall(function() edit:SetExtent(width, 24) end)
  pcall(function() edit:SetMaxTextLength(MAX_NAME) end)
  pcall(function() edit:CreateGuideText(guide or "Task name", ALIGN_LEFT) end)
  pcall(function() edit:UseSelectAllWhenFocused(false) end)
  -- Enter submits too, if this client sends the event
  pcall(function()
    edit:SetHandler("OnEnterPressed", function()
      local ok, err = pcall(onEnter or submitTask)
      if not ok then reportError("enter", err) end
    end)
  end)
  pcall(function() edit:Show(true) end)
  return edit
end

local function createSettings(w)
  -- The game's own window (title bar, close button, Esc closes it) like the Timers
  -- addon; our dark panel if that isn't available.
  local TOP = 44
  local height = TOP + 728
  local okNative, p = pcall(function()
    local x = api.Interface:CreateWindow("taskmasterSettings", "Taskmaster", PANEL_W, height)
    pcall(function() x:SetTitle("Taskmaster") end)
    -- no sound of its own: it stays open (parked off screen) after the first time,
    -- so Taskmaster plays the open/close sounds itself
    pcall(function() x:SetSounds("") end)
    pcall(function() x:SetCloseOnEscape(true) end)
    -- Settings stays pinned beside the list, so it can't be dragged: the game's
    -- own title-bar drag on a window anchored to another one crashed the client
    pcall(function() x:EnableDrag(false) end)
    pcall(function() x.titleBar:EnableDrag(false) end)
    pcall(function() x.titleBar:SetHandler("OnDragStart", function() end) end)
    pcall(function() x.titleBar:SetHandler("OnDragStop", function() end) end)
    pcall(function() x:SetHandler("OnDragStart", function() end) end)
    pcall(function() x:SetHandler("OnDragStop", function() end) end)
    -- The X button parks the window like the cog does (see redraw), instead of
    -- really closing it, so reopening doesn't replay the game's opening animation
    pcall(function()
      x.titleBar.closeButton:SetHandler("OnClick", function(_, arg)
        if arg == "RightButton" then return end
        local ok3, err3 = pcall(closeSettings)
        if not ok3 then reportError("settings", err3) end
      end)
    end)
    return x
  end)
  if okNative and p ~= nil then
    P = NATIVE_P
    S.panelNative = true
    -- The window's own close button and Esc hide it: keep our state in step
    pcall(function()
      p:SetHandler("OnHide", function()
        S.panelLive = false
        if panelShown then
          panelShown = false
          if settingsOpen then
            local ok2, err2 = pcall(closeSettings)
            if not ok2 then reportError("settings", err2) end
          end
        end
      end)
    end)
  else
    TOP = 34
    height = TOP + 728
    p = api.Interface:CreateEmptyWindow("taskmasterSettings")
    p:SetExtent(PANEL_W, height)
    createBackground(p)
    local t = addLabel(p, "taskmasterSetTitle", 14, 10, PANEL_W - 60, 16)
    t:SetText("TASKMASTER SETTINGS")
    setColor(t, GOLD)
    local close = iconButton(p, "taskmasterSetClose", skin(BUTTON_BASIC, "WINDOW_SMALL_CLOSE"), nil,
      closeSettings, "[x]", GOLD)
    pcall(function()
      close:RemoveAllAnchors()
      close:AddAnchor("TOPRIGHT", p, -5, 5)
    end)
  end
  panel = p

  local function lbl(id, x, y, width, text, color, onClick, tip)
    local l = addLabel(p, id, x, y, width, 18, onClick)
    pcall(function() l.style:SetShadow(P.shadow) end)
    if text ~= nil then l:SetText(text) end
    setColor(l, color or P.text)
    if tip ~= nil then hook(l, tip, false) end
    return l
  end
  local function check(id, x, y, width, onClick, tip)
    local l = lbl(id, x, y, width, nil, P.text, onClick, tip)
    makeCheckable(l)
    return l
  end
  local function heading(id, y, text)
    local l = lbl(id, 16, y, PANEL_W - 32, text, P.head)
    pcall(function() l.style:SetFontSize(FONT_SIZE.LARGE) end)
    -- thin rule under each heading
    pcall(function()
      local r = p:CreateColorDrawable(P.head[1], P.head[2], P.head[3], 0.35, "artwork")
      r:AddAnchor("TOPLEFT", p, 16, y + 20)
      r:SetExtent(PANEL_W - 32, 1)
    end)
  end

  local y = TOP
  heading("taskmasterSetLists", y, "Lists")
  -- Game buttons (they show a pressed state): < name > on top, then New / Rename / Delete
  local function arrow(id, key, fallback, x, onClick)
    local b = iconButton(p, id, skin(BUTTON_BASIC, key), nil, onClick, fallback, P.link)
    pcall(function()
      b:RemoveAllAnchors()
      b:AddAnchor("TOPLEFT", p, x, y + 21)
    end)
    return b
  end
  w.listPrev = arrow("taskmasterListPrev", "PAGE_PREV", "<", 16, function()
    local n, a = #K.listNames(), K.activeList()
    K.switchList(a > 1 and a - 1 or n)
  end)
  hook(w.listPrev, "Previous list", false)
  w.listName = lbl("taskmasterListName", 44, y + 26, PANEL_W - 88, nil, P.head)
  pcall(function() w.listName.style:SetAlign(ALIGN.CENTER) end)
  pcall(function() w.listName.style:SetFontSize(FONT_SIZE.LARGE) end)
  -- centred on the arrows' height, so the name lines up with them
  pcall(function()
    w.listName:RemoveAllAnchors()
    w.listName:SetExtent(PANEL_W - 88, 20)
    -- the font sits a little high in its box, so nudge it down
    w.listName:AddAnchor("LEFT", w.listPrev, "RIGHT", 4, 2)
  end)
  w.listNext = arrow("taskmasterListNext", "PAGE_NEXT", ">", PANEL_W - 40, function()
    local n, a = #K.listNames(), K.activeList()
    K.switchList(a < n and a + 1 or 1)
  end)
  hook(w.listNext, "Next list", false)
  pcall(function()
    w.listName:RemoveAllAnchors()
    w.listName:AddAnchor("LEFT", w.listPrev, "RIGHT", 2, 2)
    w.listName:AddAnchor("RIGHT", w.listNext, "LEFT", -2, 2)
    w.listName:SetHeight(20)
  end)
  -- Rename edits the name in place: the name turns into a text box until saved
  local function boxText()
    local t = ""
    pcall(function() t = win.listEdit:GetText() or "" end)
    t = trim(string.gsub(t, "[\r\n]", " "))
    if #t > 24 then t = string.sub(t, 1, 24) end
    return t
  end
  local function save()
    local t = boxText()
    pcall(function() win.listEdit:ClearFocus() end)
    S.renaming = false
    if t ~= "" then K.renameList(t) else redraw() end
  end
  w.listEdit = createEdit(p, "taskmasterListEdit", PANEL_W - 96, "List name", save)
  if w.listEdit ~= nil then
    pcall(function()
      w.listEdit:SetMaxTextLength(24)
      w.listEdit:AddAnchor("LEFT", w.listPrev, "RIGHT", 4, 0)
      w.listEdit:AddAnchor("RIGHT", w.listNext, "LEFT", -4, 0)
      w.listEdit:Show(false)
    end)
  end
  w.listNew = addButton(p, "taskmasterListNew", 16, y + 60, 84, "New list", function()
    K.newList()
    K.startRename() -- name it straight away
  end)
  hook(w.listNew, "Starts an empty list", false)
  w.listRename = addButton(p, "taskmasterListRename", 106, y + 60, 84, "Rename", function()
    if S.renaming then save() else K.startRename() end
  end)
  hook(w.listRename, function()
    return S.renaming and "Saves the name (or press Enter)" or "Type a new name for this list"
  end, false)
  w.listDelete = addButton(p, "taskmasterListDelete", 196, y + 60, PANEL_W - 212, "Delete", function()
    if #K.listNames() <= 1 then return end
    if S.confirmDelete then
      S.confirmDelete = false
      K.deleteList()
    else
      S.confirmDelete = true
      S.confirmMs = 4000 -- goes back to "Delete" by itself
      redraw()
    end
  end)
  hook(w.listDelete, "Deletes this list and its tasks. Click twice to confirm", false)

  y = y + 96
  heading("taskmasterSetTasks", y, "Tasks")
  w.addHint = lbl("taskmasterSetAdd", 16, y + 26, PANEL_W - 32, "Add a task")
  w.edit = createEdit(p, "taskmasterEdit", PANEL_W - 122)
  if w.edit ~= nil then
    pcall(function() w.edit:AddAnchor("TOPLEFT", p, 16, y + 46) end)
  else
    reportError("edit box", "couldn't create the text box, so tasks can't be added")
  end
  w.addButton = addButton(p, "taskmasterAdd", PANEL_W - 98, y + 44, 82, "Add", submitTask)
  w.dailyBox = check("taskmasterDailyBox", 16, y + 76, PANEL_W - 32, function()
    newIsDaily = not newIsDaily
    redraw()
  end, "Daily tasks untick themselves at the daily reset")
  w.modeReset = check("taskmasterModeReset", 38, y + 96, 120, function()
    settings.resetMode = "reset"
    api.SaveSettings()
    redraw()
  end, "Daily tasks untick at midnight ET, even if you're still playing")
  w.modeLogin = check("taskmasterModeLogin", 160, y + 96, PANEL_W - 176, function()
    settings.resetMode = "session"
    api.SaveSettings()
    redraw()
  end, "Daily tasks untick the next time you log in after midnight ET. If you stay logged in overnight, they stay ticked")
  w.timesBox = lbl("taskmasterTimes", 16, y + 118, PANEL_W - 32, nil, P.link, function()
    newTimes = newTimes % MAX_TIMES + 1
    redraw()
  end, "For tasks you do more than once. Each click in the list counts one. Click to change")
  w.optionalBox = check("taskmasterOptional", 16, y + 140, PANEL_W - 32, function()
    newOptional = not newOptional
    redraw()
  end, "Optional tasks don't count toward the done/total count")
  -- Weekdays: one small toggle per day
  lbl("taskmasterDaysName", 16, y + 162, 40, "Days:")
  w.dayToggles = {}
  local LETTERS = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
  for d = 0, 6 do
    local dd = d
    w.dayToggles[d + 1] = lbl("taskmasterDay" .. d, 56 + d * 33, y + 162, 32, LETTERS[d + 1], P.link,
      function()
        local bit = 2 ^ dd
        if newDays == ALL_DAYS then
          newDays = bit -- first pick: only this day
        elseif hasDay(newDays, dd) then
          newDays = newDays - bit
          if newDays == 0 then newDays = ALL_DAYS end -- none picked: every day
        else
          newDays = newDays + bit
        end
        redraw()
      end, "Pick the days this task shows on. None picked = every day")
  end
  w.questBox = lbl("taskmasterQuest", 16, y + 184, PANEL_W - 32, nil, P.link, function()
    -- linked: click to unlink. Not linked: the list below already shows matches.
    if newQuest ~= nil then
      newQuest = nil
      lastSearchText = nil
      redraw()
    end
  end, function()
    if newQuest ~= nil then
      return "Linked: " .. linkedNames(newQuest) .. ". The task ticks itself once all of these are turned in. Click to unlink them all"
    end
    return "Type part of a daily quest's name in the box above, then click it in the list. You can link several"
  end)
  -- Search results: up to 5 quests matching the name box, shown where the hints are
  w.questResults = {}
  for k = 1, QUEST_RESULTS do
    local kk = k
    w.questResults[k] = lbl("taskmasterQuestHit" .. k, 26, y + 204 + (k - 1) * 18, PANEL_W - 42, nil, P.link,
      function()
        local q = shownResults[kk]
        if q == nil then return end
        newQuest = newQuest or {}
        if #newQuest < K.MAX_LINKS and not hasQuest(newQuest, q.id) then newQuest[#newQuest + 1] = q.id end
        -- Shift+click keeps the search so you can pick several; a plain click clears
        -- the box for your own task name
        local shift = false
        pcall(function() shift = api.Input:IsShiftKeyDown() == true end)
        if shift then S.clearAfterShift = true else pcall(function() win.edit:SetText("") end) end
        lastSearchText = nil
        redraw()
      end, "Click to link this quest. Shift+click to link it and keep searching")
    pcall(function() w.questResults[k].style:SetEllipsis(true) end)
  end
  w.questMore = lbl("taskmasterQuestMore", 26, y + 204 + QUEST_RESULTS * 18, PANEL_W - 42, nil, P.text)
  w.hint1 = lbl("taskmasterSetHint1", 16, y + 206, PANEL_W - 32, "Click a task in the list to edit it.")
  w.hint2 = lbl("taskmasterSetHint2", 16, y + 224, PANEL_W - 32, "Arrows reorder tasks, the bin removes one.")
  w.hint3 = lbl("taskmasterSetHint3", 16, y + 242, PANEL_W - 32, "Type a quest's name to link one or more.")

  y = y + 322
  heading("taskmasterSetTimers", y, "Timers")
  w.showDayBox = check("taskmasterShowDay", 16, y + 26, 80, function() toggleOnByDefault("showDay") end,
    "Play time today, all sessions")
  w.showSessionBox = check("taskmasterShowSession", 100, y + 26, 92, function() toggleOffByDefault("showSession") end,
    "This play session")
  w.showTaskBox = check("taskmasterShowTask", 16, y + 46, 180, function() toggleOnByDefault("showTaskTimer") end,
    "Time since you last ticked a task")
  w.graceBox = lbl("taskmasterGrace", 16, y + 68, PANEL_W - 32, nil, P.link, cycleGrace,
    "Offline this long or less keeps the session going. Click to change")
  w.idleBox = lbl("taskmasterIdle", 16, y + 88, PANEL_W - 32, nil, P.link, cycleIdle,
    "Timers pause after this long without moving, clicking or casting. Click to change")
  w.headTimersBox = check("taskmasterHeadTimers", 16, y + 108, PANEL_W - 32,
    function() toggleOnByDefault("headerTimers") end,
    "Shows the timers next to the task count instead of on their own lines")
  w.popBox = check("taskmasterPopTimers", 16, y + 128, PANEL_W - 32,
    function() toggleOffByDefault("timersPopout") end,
    "A small window of their own that you can Shift+drag anywhere, e.g. the middle of the screen")

  y = y + 158
  heading("taskmasterSetWindow", y, "Window")
  w.lockBox = check("taskmasterLock", 16, y + 26, 150, function() toggleOffByDefault("locked") end,
    "Stops the window from being dragged")
  w.soundBox = check("taskmasterSound", 172, y + 26, PANEL_W - 188, function()
    toggleOnByDefault("taskSound")
  end, "Plays a ding when a task is finished")
  w.sizeBox = lbl("taskmasterSize", 16, y + 48, PANEL_W - 32, nil, P.link, function()
    local steps = { 85, 100, 115, 130, 150 }
    local cur, nextV = settings.uiScale or 100, 100
    for i, v in ipairs(steps) do
      if v == cur then nextV = steps[i % #steps + 1] end
    end
    settings.uiScale = nextV
    api.SaveSettings()
    redraw()
  end, "Makes the whole window and its text bigger or smaller. Click to change")
  w.backingBox = lbl("taskmasterBacking", 16, y + 68, PANEL_W - 32, nil, P.link, function()
    local order = { off = "light", light = "strong", strong = "off" }
    settings.textBacking = order[backingKey()]
    api.SaveSettings()
    redraw()
  end, "Dark strips behind the text, for see-through backgrounds. Click to change")

  -- Click-to-set bars: 10 blocks for 10 %..100 %
  w.sliders = {}
  local function slider(id, yy, text, key, tip)
    lbl(id .. "Name", 16, yy, 84, text, P.text, nil, tip)
    local sl = { key = key, segs = {} }
    for i = 1, 10 do
      local seg = addLabel(p, id .. "Seg" .. i, 104 + (i - 1) * 14, yy + 3, 12, 12, function()
        local v = i * 10
        -- first block again = fully clear (not for Mouse-over, so the window can't vanish)
        if i == 1 and pct(key) == 10 and key ~= "hoverOpacity" then v = 0 end
        settings[key] = v
        api.SaveSettings()
        redraw()
      end)
      local ok, d = pcall(function()
        local c = seg:CreateColorDrawable(0.25, 0.23, 0.20, 0.9, "background")
        c:AddAnchor("TOPLEFT", seg, 0, 0)
        c:AddAnchor("BOTTOMRIGHT", seg, 0, 0)
        return c
      end)
      if ok and d ~= nil then sl.segs[i] = d end
    end
    sl.value = lbl(id .. "Value", 250, yy, 40, nil, P.link)
    w.sliders[#w.sliders + 1] = sl
  end
  slider("taskmasterOpacity", y + 94, "Background", "opacity",
    "Background opacity. Click the first block twice for 0%")
  slider("taskmasterHoverOpacity", y + 116, "Mouse-over", "hoverOpacity",
    "Background opacity while the mouse is over the window")

  p:AddAnchor("TOPRIGHT", w, "TOPLEFT", S.panelDX, S.panelDY)
  p:Show(false)
  panelShown = false
  S.panelLive = false
end

local function createWindow()
  local w = api.Interface:CreateEmptyWindow("taskmasterWindow")
  w:SetExtent(WIN_W, 200)
  win = w
  w.backings = {}
  createBackground(w)
  tooltip = createTooltip(w)

  local function main(widget, tip)
    hook(widget, tip, true)
    return widget
  end

  -- Clock icon + title (drag the title to move the window)
  pcall(function()
    local icon = w:CreateChildWidget("button", "taskmasterClock", 0, true)
    icon:AddAnchor("TOPLEFT", w, 8, 7)
    icon:SetExtent(24, 24)
    local tex = icon:CreateImageDrawable(TEXTURE_PATH.HUD, "background")
    tex:SetTextureInfo("clock")
    tex:SetExtent(24, 24)
    tex:AddAnchor("TOPLEFT", icon, 0, 0)
    w.clock = icon
  end)
  if w.clock ~= nil then
    pcall(function() w.clock:RegisterForClicks("RightButton") end) -- right-click pops the timers out
    onClickSafe(w.clock, "clock", toggleTimers)
    main(w.clock, function()
      return (settings.timersHidden == true and "Show timers" or "Hide timers")
        .. "\nRight-click: " .. (settings.timersPopout == true and "put timers back" or "pop timers out") .. dragHint()
    end)
  end
  w.title = addLabel(w, "taskmasterTitle", w.clock and 36 or 12, 10, 150, 18)
  pcall(function() w.title.style:SetFontSize(FONT_SIZE.LARGE) end)
  enableDrag(w.title, w)
  -- With more than one list, clicking the title switches to the next one
  onClickSafe(w.title, "title", function()
    local shift = false
    pcall(function() shift = api.Input:IsShiftKeyDown() == true end)
    if shift then return end -- that's a drag
    local n, a = #K.listNames(), K.activeList()
    if n > 1 then K.switchList(a < n and a + 1 or 1) end
  end)
  main(w.title, function()
    local tip = settings.locked == true and "Window locked (unlock in Settings)" or "Shift+click to drag"
    if #K.listNames() > 1 then tip = "Click: next list (" .. K.listNames()[K.activeList() % #K.listNames() + 1] .. ")\n" .. tip end
    return tip
  end)

  -- Compact timers in the title bar (Settings > Timers > Show in the title bar)
  w.headTimers = main(addLabel(w, "taskmasterHeadTimerText", w.clock and 36 or 12, 10, 150, 18), function()
    local parts = {}
    if settings.showDay ~= false then parts[#parts + 1] = "Today " .. fmtTime(daySecs) end
    if settings.showSession == true then parts[#parts + 1] = "Session " .. fmtTime(sessionSecs) end
    if settings.showTaskTimer ~= false then
      parts[#parts + 1] = "Since last task " .. fmtTime(sessionSecs - lastTaskMark)
    end
    local s = table.concat(parts, ", ")
    if pausedWhy ~= nil then s = s .. " (paused: " .. pausedWhy .. ")" end
    return s .. dragHint()
  end)
  enableDrag(w.headTimers, w)
  w.headTimers:Show(false)

  -- Cog (the Timers addon's BUTTON_CONTENTS.APPELLATION skin) and minimize icon
  w.cog = iconButton(w, "taskmasterCog", skin(BUTTON_CONTENTS, "APPELLATION"), nil, toggleSettings, "[O]", GOLD)
  pcall(function()
    w.cog:RemoveAllAnchors()
    w.cog:AddAnchor("TOPRIGHT", w, -34, 9)
  end)
  main(w.cog, function() return "Settings" .. dragHint() end)

  local okMin = pcall(function()
    local b = w:CreateChildWidget("button", "taskmasterMinIcon", 0, true)
    b:SetExtent(16, 18)
    b:AddAnchor("TOPRIGHT", w, -10, 9)
    local function icon(yy)
      local t = b:CreateImageDrawable(TEXTURE_PATH.HUD, "background")
      t:SetTexture(TEXTURE_PATH.HUD)
      t:SetCoords(754, yy, 26, 28)
      t:AddAnchor("TOPLEFT", b, 0, 0)
      t:SetExtent(16, 18)
      return t
    end
    w.minIcon = icon(121)
    w.maxIcon = icon(94)
    w.maxIcon:Show(false)
    b:Show(true)
    onClickSafe(b, "minimize", toggleMinimized)
    w.minButton = b
  end)
  if not okMin then
    w.minIcon, w.maxIcon = nil, nil
    w.minButton = addLabel(w, "taskmasterMin", WIN_W - 34, 10, 24, 18, toggleMinimized)
    setColor(w.minButton, GOLD)
  end
  main(w.minButton, function() return "Minimize / restore" .. dragHint() end)
  -- Shift+drag works from anywhere on the title bar: the empty corners (the window
  -- itself) and the icons too. A plain click on an icon still just clicks it.
  for _, h in ipairs({ w, w.clock, w.cog, w.minButton }) do
    if h ~= nil then pcall(enableDrag, h, w) end
  end

  -- Progress bar under the title
  pcall(function()
    w.barTrack = w:CreateColorDrawable(0.25, 0.23, 0.20, 0.9, "artwork")
    w.barTrack:AddAnchor("TOPLEFT", w, 12, 34)
    w.barTrack:SetExtent(WIN_W - 24, 3)
    w.barFill = w:CreateColorDrawable(GOLD[1], GOLD[2], GOLD[3], 0.95, "overlay")
    w.barFill:AddAnchor("TOPLEFT", w, 12, 34)
    w.barFill:SetExtent(1, 3)
  end)

  -- Timer names (gold) and values (bright) in two columns
  local function timerName(id, text, tip)
    local l = addLabel(w, id, 12, LIST_TOP, VALUE_X - 16, 18)
    l:SetText(text)
    setColor(l, GOLD)
    addBacking(w, l)
    return main(l, tip)
  end
  w.dayName = timerName("taskmasterDayName", "Today", "Play time today, across all sessions")
  w.sessionName = timerName("taskmasterSessionName", "Session",
    "This session. Survives character switches and short disconnects")
  w.taskName = timerName("taskmasterSinceName", "Since last task", "Time since you last ticked a task")
  w.dayLabel = main(addLabel(w, "taskmasterDay", VALUE_X, LIST_TOP, 150, 18))
  w.sessionLabel = main(addLabel(w, "taskmasterSession", VALUE_X, LIST_TOP, 120, 18))
  w.taskLabel = main(addLabel(w, "taskmasterSince", VALUE_X, LIST_TOP, 150, 18))
  w.sessionRestart = iconButton(w, "taskmasterRestart", skin(BUTTON_BASIC, "RESET"), { 18, 18 },
    restartSession, "restart", RED)
  main(w.sessionRestart, "Start a new session")

  -- Divider between timers and tasks
  pcall(function()
    local d = w:CreateChildWidget("label", "taskmasterDivider", 0, true)
    d:SetExtent(WIN_W - 24, 1)
    local c = d:CreateColorDrawable(GOLD[1], GOLD[2], GOLD[3], 0.35, "background")
    c:AddAnchor("TOPLEFT", d, 0, 0)
    c:AddAnchor("BOTTOMRIGHT", d, 0, 0)
    w.divider = d
  end)

  w.allBox = main(addLabel(w, "taskmasterAllBox", 12, LIST_TOP, 160, 18, function()
    setAll(not allShownDone())
  end), function()
    return allShownDone() and "Untick all of today's tasks" or "Tick all of today's tasks"
  end)
  makeCheckable(w.allBox)
  addBacking(w, w.allBox)

  w.rows = {}
  for i = 1, MAX_TASKS do
    local row = {}
    row.check = main(addLabel(w, "taskmasterTask" .. i, 12, LIST_TOP, WIN_W - 90, 18,
      function() if row.ti then clickTask(row.ti) end end), function() return row.tipFn() end)
    row.tipFn = function()
        local t = row.ti and tasks[row.ti]
        if t == nil or t.quest == nil or #t.quest == 0 then return nil end
        -- quests still to do first; past 12 lines the rest is summed up
        local todo, done = {}, {}
        for _, id in ipairs(t.quest) do
          if questDone(id) then done[#done + 1] = id else todo[#todo + 1] = id end
        end
        local out, room = {}, 12
        if #t.quest > room then room = room - 1 end
        for _, id in ipairs(todo) do
          if #out < room then out[#out + 1] = knownTitle(id) .. ":  0/1" end
        end
        for _, id in ipairs(done) do
          if #out < room then out[#out + 1] = knownTitle(id) .. ":  Done" end
        end
        local hidden = #t.quest - #out
        if hidden > 0 then
          local hiddenTodo = math.max(0, #todo - #out)
          out[#out + 1] = "+" .. hidden .. " more (" .. (#done) .. "/" .. #t.quest .. " done)"
          if hiddenTodo == 0 then out[#out] = "+" .. hidden .. " more done" end
        end
        return table.concat(out, "\n")
      end
    makeCheckable(row.check)
    -- A see-through button over the row: the game only plays click sounds for
    -- buttons, so this is what dings when a click finishes the task (see redraw)
    -- Two of them: one with the ding, one that never gets a sound (clearing a
    -- button's sound doesn't silence it), and redraw shows the right one.
    local function makeHit(name, withSound)
      local hit = row.check:CreateChildWidget("button", name, 0, true)
      hit:AddAnchor("TOPLEFT", row.check, 0, 0)
      hit:AddAnchor("BOTTOMRIGHT", row.check, 0, 0)
      if withSound then pcall(function() hit:SetSounds("auction_put_up") end) end
      hit:Show(not withSound)
      pcall(function() hit:Raise() end)
      hit:SetHandler("OnClick", function()
        markActive()
        local ok, err = pcall(function() if row.ti then clickTask(row.ti) end end)
        if not ok then reportError("task", err) end
      end)
      hook(hit, function() return row.tipFn() end, true)
      return hit
    end
    pcall(function()
      row.hitQuiet = makeHit("taskmasterHit" .. i, false)
      row.hitDing = makeHit("taskmasterHitDing" .. i, true)
      row.hit = row.hitQuiet
    end)
    addBacking(w, row.check)
    pcall(function() row.check.style:SetEllipsis(true) end) -- long names end in "..."
    row.took = main(addLabel(w, "taskmasterTook" .. i, WIN_W - 64, LIST_TOP, 52, 18),
      "Time this task took")
    pcall(function() row.took.style:SetAlign(ALIGN.RIGHT) end)
    setColor(row.took, DIM)
    row.up = main(iconButton(w, "taskmasterUp" .. i, skin(BUTTON_BASIC, "SLIDER_UP"), { 16, 16 },
      function() if row.ti then moveTask(row.ti, -1) end end, "^", GOLD), "Move up")
    row.down = main(iconButton(w, "taskmasterDown" .. i, skin(BUTTON_BASIC, "SLIDER_DOWN"), { 16, 16 },
      function() if row.ti then moveTask(row.ti, 1) end end, "v", GOLD), "Move down")
    row.remove = main(iconButton(w, "taskmasterRemove" .. i, skin(BUTTON_BASIC, "REMOVE"), { 18, 18 },
      function() if row.ti then removeTask(row.ti) end end, "x", RED), "Remove task")
    for _, part in ipairs({ row.up, row.down, row.remove }) do part:Show(false) end
    w.rows[i] = row
  end

  w.empty = addLabel(w, "taskmasterEmpty", 12, LIST_TOP, WIN_W - 24, 18)
  addBacking(w, w.empty)
  w.empty:SetText("No tasks yet. Click the cog to add some.")
  setColor(w.empty, DIM)
  main(w.empty)
  -- the empty parts of the window (corners, around the list) say how to move it
  hook(w, nil, true) -- the drag hint is only on the title bar

  createSettings(w)
  if panel ~= nil then pcall(function() S.panelTip = createTooltip(panel, "taskmasterPanelTip") end) end
  pcall(S.createPop)

  pcall(function() w:RemoveAllAnchors() end)
  if settings.posX ~= nil and settings.posY ~= nil then
    w:AddAnchor("TOPLEFT", "UIParent", settings.posX, settings.posY)
  else
    w:AddAnchor("TOPRIGHT", "UIParent", -260, 220)
  end
  w:Show(true)
  return w
end

-- One nudge per frame until the Settings window lines up with the task window
local function fixPanelPosition()
  local wx, wy = win:GetEffectiveOffset()
  local ww = win:GetEffectiveExtent()
  local px, py = panel:GetEffectiveOffset()
  local pw = panel:GetEffectiveExtent()
  if wx == nil or px == nil or ww == nil or pw == nil or ww <= 0 then
    S.panelFixTries = 0
    return
  end
  local unit = ww / WIN_W -- screen pixels per layout unit, roughly
  local dx = (wx - 6 * unit) - (px + pw)
  -- the game's window frame reaches a little above the size it reports
  local dy = (wy + K.PANEL_FRAME_TOP * unit) - py
  if math.abs(dx) < 2 and math.abs(dy) < 2 then
    S.panelFixTries = 0
    return
  end
  S.panelDX = S.panelDX + dx / unit
  S.panelDY = S.panelDY + dy / unit
  panel:RemoveAllAnchors()
  panel:AddAnchor("TOPRIGHT", win, "TOPLEFT", S.panelDX, S.panelDY)
end

-- Pop-out timers: a small window of their own, placed by its saved spot
S.createPop = function()
  local p = api.Interface:CreateEmptyWindow("taskmasterTimerPop")
  p:SetExtent(120, 28)
  createBackground(p)
  p.label = addLabel(p, "taskmasterTimerPopText", 10, 6, 100, 18)
  pcall(function() p.label.style:SetAlign(ALIGN.LEFT) end)
  setColor(p.label, BRIGHT)
  local function popTip()
    local names = {}
    if settings.showDay ~= false then names[#names + 1] = "Today" end
    if settings.showSession == true then names[#names + 1] = "Session" end
    if settings.showTaskTimer ~= false then names[#names + 1] = "Since last task" end
    return table.concat(names, " | ") .. dragHint() .. "\nMouse wheel: bigger / smaller"
  end
  hook(p, popTip, false)
  hook(p.label, popTip, false)
  local function savePop()
    local ok, x, y = pcall(function() return p:GetOffset() end)
    if ok and x ~= nil then settings.popX, settings.popY = x, y end
  end
  enableDrag(p, p, savePop)
  enableDrag(p.label, p, savePop) -- the text covers most of the window
  pcall(function()
    p.label:SetHandler("OnWheelUp", function() p.wheel(10) end)
    p.label:SetHandler("OnWheelDown", function() p.wheel(-10) end)
  end)
  p.place = function()
    p:RemoveAllAnchors()
    if settings.popX ~= nil then
      p:AddAnchor("TOPLEFT", "UIParent", settings.popX, settings.popY)
    else
      p:AddAnchor("TOP", "UIParent", 0, 120)
    end
  end
  p.place()
  pcall(function() p:SetScale((settings.popScale or settings.uiScale or 100) / 100) end)
  -- Mouse wheel over the timers window makes it bigger or smaller
  local function wheel(step)
    if step == nil then return end
    local v = (settings.popScale or settings.uiScale or 100) + step
    if v < 70 then v = 70 elseif v > 300 then v = 300 end
    settings.popScale = v
    pcall(function() p:SetScale(v / 100) end)
    api.SaveSettings()
  end
  p.wheel = wheel
  pcall(function()
    p:SetHandler("OnWheelUp", function() wheel(10) end)
    p:SetHandler("OnWheelDown", function() wheel(-10) end)
  end)
  p.on = false
  p:Show(false)
  S.pop = p
end

-- Screen size in pixels
K.screenSize = function()
  local sw, sh = 0, 0
  pcall(function()
    -- device pixels, the same units as GetEffectiveOffset
    local w0, h0 = tonumber(api.Interface:GetScreenWidth()), tonumber(api.Interface:GetScreenHeight())
    if w0 and h0 then sw, sh = w0, h0 end
  end)
  return sw, sh
end

-- A saved spot that is (mostly) off screen, e.g. after a resolution change, is
-- pulled back so at least the title bar can be seen
K.onScreen = function(x, y)
  local sw, sh = K.screenSize()
  if sw <= 0 or sh <= 0 then return x, y, false end
  local ww = 300
  pcall(function() ww = tonumber((win:GetEffectiveExtent())) or ww end)
  if x > sw - 60 or x + ww < 60 or y < -5 or y > sh - 40 then
    return math.max(0, math.min(x, sw - ww)), math.max(0, math.min(y, sh - 120)), true
  end
  return x, y, false
end

-- Puts the task window (and the pop-out timers) back at their default spots
K.resetPosition = function()
  settings.posX, settings.posY, settings.screenX, settings.screenY = nil, nil, nil, nil
  settings.popX, settings.popY = nil, nil
  S.placeTries = 0
  pcall(function()
    win:RemoveAllAnchors()
    win:AddAnchor("CENTER", "UIParent", 0, -60) -- middle of the screen, where it can't be missed
    win:SetAlpha(1)
    if not win:IsVisible() then win:Show(true) end
  end)
  pcall(function()
    if S.pop ~= nil and S.pop.on then
      S.pop:RemoveAllAnchors()
      S.pop:AddAnchor("CENTER", "UIParent", 0, 140) -- just below the task window
    end
  end)
  -- showing it may replay the game's open animation, which drops its Size:
  -- put the Size back over the next few frames, then remember the new spot
  S.winRescale = 3
  S.wasReset = true
  pcall(function()
    if S.pop ~= nil and S.pop.on then
      local x, y = S.pop:GetOffset()
      if x ~= nil then settings.popX, settings.popY = x, y end
    end
  end)
  api.SaveSettings()
  info("Window moved back to its default spot.")
end

local function onUpdate(_, dt)
  dt = dt or 0
  if S.confirmDelete then
    S.confirmMs = (S.confirmMs or 0) - dt
    if S.confirmMs <= 0 or not settingsOpen then
      S.confirmDelete = false
      pcall(redraw)
    end
  end
  if (S.winRescale or 0) > 0 then
    S.winRescale = S.winRescale - 1
    pcall(function() win:SetScale((settings.uiScale or 100) / 100) end)
    pcall(function()
      if S.pop ~= nil then S.pop:SetScale((settings.popScale or settings.uiScale or 100) / 100) end
    end)
    if S.winRescale == 0 then S.needPlace = true end
  end
  if S.needPlace then
    -- first frame after loading, or after Size changed: put the window back on
    -- its saved screen spot (or remember where it is if it has none yet)
    S.needPlace = false
    pcall(function()
      if settings.screenX ~= nil and settings.screenY ~= nil and settings.posX ~= nil then
        local x, y, moved = K.onScreen(settings.screenX, settings.screenY)
        placeWindowAt(x, y)
        if moved then info("Window was off screen, moved it back.") end
      else
        settings.screenX, settings.screenY = win:GetEffectiveOffset()
        if S.wasReset then
          -- keep the reset spot for next login too
          S.wasReset = false
          local x, y = win:GetOffset()
          if x ~= nil then settings.posX, settings.posY = x, y end
          api.SaveSettings()
        end
      end
    end)
  end
  if S.placeTries > 0 then
    S.placeTries = S.placeTries - 1
    if not pcall(placeStep) then S.placeTries = 0 end
    if S.placeTries == 0 then pcall(function() win:SetAlpha(1) end) end
  end
  if S.panelScaleMs > 0 and settingsOpen and panel ~= nil then
    S.panelScaleMs = S.panelScaleMs - dt
    pcall(function() panel:SetScale((settings.uiScale or 100) / 100) end)

    if S.panelFixTries < 2 then S.panelFixTries = 2 end
  end
  if S.panelFixTries > 0 and settingsOpen and panel ~= nil then
    S.panelFixTries = S.panelFixTries - 1
    if not pcall(fixPanelPosition) then S.panelFixTries = 0 end
  end
  clockSecs = clockSecs + dt / 1000
  if pausedWhy == nil then
    sessionSecs = sessionSecs + dt / 1000
    daySecs = daySecs + dt / 1000
  end
  sinceHover = sinceHover + dt
  if sinceHover >= HOVER_CHECK_MS then
    sinceHover = 0
    pcall(updateHover)
  end
  sinceTick = sinceTick + dt
  if sinceTick >= TICK_MS then
    sinceTick = 0
    local okA, errA = pcall(updatePause)
    if not okA then reportError("away check", errA) end
    local okT, errT = pcall(updateTimers)
    if not okT then reportError("timers", errT) end
  end
  if settingsOpen then
    sinceSearch = sinceSearch + dt
    if sinceSearch >= 250 then
      sinceSearch = 0
      pcall(updateQuestResults, false)
    end
  end
  sinceQuest = sinceQuest + dt
  if sinceQuest >= QUEST_CHECK_MS then
    sinceQuest = 0
    pcall(checkQuests)
  end
  sinceSave = sinceSave + dt
  if sinceSave >= SAVE_EVERY_MS then
    sinceSave = 0
    pcall(saveSession) -- so a crash only loses the last few seconds
  end
  sinceResetCheck = sinceResetCheck + dt
  if sinceResetCheck >= RESET_CHECK_MS then
    sinceResetCheck = 0
    local ok2, err2 = pcall(checkReset)
    if not ok2 then reportError("reset", err2) end
  end
end

-- A quest was accepted, updated or turned in: remember it for linking, link any
-- task with the same name, then check whether linked tasks are now done.
onQuestEvent = function(qType, title)
  local id = tonumber(qType)
  if id == nil then return end
  if type(title) ~= "string" or title == "" then title = nil end
  rememberQuest(id, title)
  local title = knownTitle(id)
  local linked = false
  for _, t in ipairs(tasks) do
    if t.quest == nil and string.lower(t.name) == string.lower(title) then
      t.quest = { id }
      linked = true
    end
  end
  if linked then saveTasks() end
  checkQuests()
  if settingsOpen then redraw() end
end

local function OnLoad()
  settings = api.GetSettings(SETTINGS_ID)
  -- Fresh activity state on every login / character switch
  pausedWhy, lastPos, lastActivity = nil, nil, clockSecs
  loadTasks()
  local file = readSessionFile()
  loadKnownQuests(file.quests)
  daySecs = tonumber(file.daySecs) or 0
  dayKey = tonumber(file.day)
  local today = currentResetDay()
  if today ~= nil and dayKey ~= nil and today ~= dayKey then
    daySecs = 0 -- a new day since the last save
  end
  if today ~= nil then dayKey = today end
  -- If session.txt was written before but can't be read back, say so once
  if file.sessionSecs == nil and settings.sessionFileOK == true then
    reportError("session file", "couldn't read " .. SESSION_FILE .. ", so Today and Session restarted")
  end
  local resumed = resumeOrStartSession(file)
  local ok, err = pcall(createWindow)
  if not ok then
    reportError("window", err)
    return
  end
  local okC, errC = pcall(checkReset)
  if not okC then reportError("reset", errC) end
  if not resumed then pcall(applyPendingReset) end
  win:SetHandler("OnUpdate", onUpdate)
  win:SetHandler("OnEvent", function(_, event, a1, a2, a3)
    if event == "MOUSE_DOWN" then
      markActive()
    elseif event == "SPELLCAST_SUCCEEDED" then
      -- these also fire for your target and party members: only your own casts count
      if a1 == "player" then markActive() end
    elseif event == "SPELLCAST_START" then
      if a3 == "player" then markActive() end
    elseif event == "QUEST_CONTEXT_UPDATED" then
      pcall(onQuestEvent, a1)
    elseif event == "UPDATE_TODAY_ASSIGNMENT" then
      -- daily contracts (family, guild, gathering...) are quests too
      if type(a1) == "table" and tonumber(a1.questType) ~= nil then
        pcall(onQuestEvent, a1.questType, a1.title)
      end
    end
  end)
  pcall(function() win:RegisterEvent("QUEST_CONTEXT_UPDATED") end)
  pcall(function() win:RegisterEvent("UPDATE_TODAY_ASSIGNMENT") end)
  for _, e in ipairs(ACTIVITY_EVENTS) do
    pcall(function() win:RegisterEvent(e) end)
  end
  local okR, errR = pcall(redraw)
  if not okR then reportError("redraw", errR) end
  pcall(updateTimers)
  -- One chat line per play session, not on every character switch or reload
  if not resumed then
    local d, n = progress()
    info("Loaded. " .. d .. "/" .. n .. " tasks done today.")
  end
  if nowDaySec() == nil then
    reportError("session", "the game clock isn't readable (" .. type(lastClockRaw) .. ": "
      .. tostring(lastClockRaw) .. "), so the session restarts on every login")
  end
end

local function OnUnload()
  clearFocus()
  if S.chatBus ~= nil then
    pcall(S.chatBus.Unregister, "Taskmaster")
    S.chatBus = nil
  elseif S.chatHooked then
    -- release the chat hook taken in OnLoad
    pcall(function() api.On("CHAT_MESSAGE", function() return end) end)
    S.chatHooked = false
  end
  for _, name in ipairs({ "Settings", "Min", "Timers", "Pop" }) do
    local sw = S.soundSlots and S.soundSlots[name]
    if sw ~= nil then pcall(function() sw:SetSounds("") sw:Show(false) api.Interface:Free(sw) end) end
  end
  S.soundSlots = nil
  if settings ~= nil then
    pcall(saveSession)
    api.SaveSettings()
  end
  for _, x in ipairs({ tooltip, panel, S.pop, win }) do
    if x ~= nil then
      pcall(function() x:Show(false) end)
      pcall(function() api.Interface:Free(x) end)
    end
  end
  win, panel, tooltip, settingsOpen, panelShown, editIndex = nil, nil, nil, false, false, nil
  S.panelLive, S.panelNative, S.pop = false, false, nil
  lastBgAlpha, lastTimerText, timersDirty = nil, {}, true
end

-- "!taskmaster" in chat resets the window. Chat goes through the ChatBus addon when
-- it is installed (the game gives CHAT_MESSAGE to one addon only, and ChatBus shares
-- it); without ChatBus, Taskmaster hooks chat itself, as the ChatBus docs suggest
K.onChat = function(_, _, _, name, message)
  local msg = type(message) == "string" and message:lower():gsub("^%s+", ""):gsub("%s+$", "") or ""
  if msg ~= "!taskmaster" and msg ~= "!taskmaster reset" then return end
  local me
  pcall(function() me = api.Unit:GetUnitNameById(api.Unit:GetUnitId("player")) end)
  if me == nil or name == nil or name == me then pcall(K.resetPosition) end
end

local function OnLoadWithChat()
  OnLoad()
  pcall(K.addEscMenuButton)
  pcall(function()
    local ok, bus = pcall(require, "ChatBus/bus")
    if ok and type(bus) == "table" and type(bus.Register) == "function" and bus.Register("Taskmaster", K.onChat) then
      S.chatBus = bus
    else
      -- ChatBus is not installed (or refused the listener): hook chat directly
      api.On("CHAT_MESSAGE", K.onChat)
      S.chatHooked = true
    end
  end)
end

taskmaster_addon.OnLoad = OnLoadWithChat
-- the gear next to Taskmaster in the game's addon list brings the window back
taskmaster_addon.OnSettingToggle = function() pcall(K.resetPosition) end
taskmaster_addon.OnUnload = OnUnload

return taskmaster_addon
