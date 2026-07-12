-- CHRONICLE_DB is the only intentional global: it is the SavedVariable declared
-- in the .toc, so WoW must be able to find it by name in the global environment.
-- Everything else in this file is file-local to avoid polluting the shared
-- addon namespace (and colliding with other addons).
CHRONICLE_DB = {}

local SKILL_LINES = {
  [794] = "Archaeology",
  [171] = "Alchemy",
  [164] = "Blacksmith",
  [185] = "Cooking",
  [333] = "Enchanting",
  [202] = "Engineer",
  [129] = "First Aid",
  [356] = "Fishing",
  [182] = "Herbalism",
  [773] = "Inscription",
  [755] = "Jewelcrafting",
  [165] = "Leatherworking",
  [186] = "Mining",
  [393] = "Skinning",
  [197] = "Tailoring"
}
local MAX_QUESTS_NUMBER = 70000
local MAX_GRAPH_HEIGHT = 500
local GRAPH_WIDTH = 610
-- Minimum number of day columns a chart always spans, so a brand-new install
-- shows a sensible timeline instead of one bar stretched across the whole width.
local MIN_CHART_DAYS = 14
-- Below this per-day column width the chart stops shrinking and starts to scroll.
local MIN_COL_WIDTH = 1

-- Mutable session state, re-initialised at 00:00 / on login.
local LOGGED_HKS_ALL       -- all HKs counted at the start of the session
local LOGGED_HKS_TODAY     -- 'today_hks' at the start of the session
local LOGGED_TS
local LOGGED_PLAYED_TODAY
local LOGGED_DAY           -- DAY at the start of the session
local YEAR, MONTH, DAY
local REALM, PLAYER
local LATEST_TIME_PLAYED
local MAX_PROF_SKILL

local version, build, rdate, tocversion = GetBuildInfo()

-- Per-client capabilities (Classic Era -> Cataclysm Classic).
-- We feature-detect APIs instead of relying on a single "is classic" flag, so
-- the same Chronicle.lua loads across expansions from a suffixed .toc.
local function get_max_prof_skill(tv)
  if tv < 20000 then return 300      -- Vanilla / Classic Era
  elseif tv < 30000 then return 375  -- TBC
  elseif tv < 40000 then return 450  -- WotLK
  elseif tv < 50000 then return 525  -- Cataclysm
  elseif tv < 60000 then return 600  -- Mists of Pandaria
  else return 600 end                -- retail fallback
end

local CAPS = {
  -- Retail exposes GetProfessions; Classic-line clients use skill lines.
  professions = GetProfessions and "modern" or "skilllines",
  -- Achievements exist from WotLK onward (and retail); absent on Vanilla/TBC.
  achievements = GetTotalAchievementPoints ~= nil,
  maxProfSkill = get_max_prof_skill(tocversion),
  -- C_QuestLog namespace on modern/Classic clients, global on very old ones.
  isQuestCompleted = (C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted)
    or IsQuestFlaggedCompleted,
  -- Bulk API: returns a list of every completed quest id in one call. When
  -- present we count via #list instead of probing every id individually.
  getAllCompletedQuests = C_QuestLog and C_QuestLog.GetAllCompletedQuestIDs,
}

MAX_PROF_SKILL = CAPS.maxProfSkill

-- Forward declarations: everything below is file-local. These are declared up
-- front so closures (slash handler, timers, event handlers) and mutually
-- recursive functions can all reference each other regardless of definition
-- order. `function foo()` then assigns to the local, not to a global.
local frame
local buttonQ, buttonTP, buttonLevels, buttonFishing, buttonFirstAid, buttonGold, buttonCooking, buttonHKs
local frameTitle, chartTitle, curDate
local current_draw  -- re-invokes the chart currently on screen (for zoom/redraw)
local setupButton, request_time_played, saveLevelInfo
local handle_prof_info, handle_profs_classic, handle_quests, count_quests_completed
local handle_money, handle_achievements, init_db, handle_date_change
local init_today_played, init_today_hks, handle_today_played, handle_today_hks
local count_hk_total
local draw_time_played, draw_quests_done, draw_gold, draw_achievs, draw_hks, draw_prof, draw_levels
local get_max_val, draw_grid_lines, get_date, get_time

-- --- small helpers -------------------------------------------------------
-- Split a timestamp into the year/month/day string keys used by the DB.
local function ymd(ts)
  return date('%Y', ts), date('%m', ts), date('%d', ts)
end

-- Walk/create a chain of nested tables and return the innermost one.
local function ensure_path(root, ...)
  local t = root
  for i = 1, select('#', ...) do
    local k = select(i, ...)
    if not t[k] then t[k] = {} end
    t = t[k]
  end
  return t
end

-- The current character's daily data table for the active YEAR/MONTH/DAY.
-- init_db() guarantees the chain exists before any of these are called.
local function today_data()
  return CHRONICLE_DB[REALM][PLAYER]['data'][YEAR][MONTH][DAY]
end

-- Read a field for a specific day without creating anything; nil if missing.
local function day_value(y, m, d, field)
  local data = CHRONICLE_DB[REALM][PLAYER]['data']
  local yt = data[y]; if not yt then return nil end
  local mt = yt[m]; if not mt then return nil end
  local dt = mt[d]; if not dt then return nil end
  return dt[field]
end

-- The per-day table under a profession, or nil if that day has no record.
local function prof_day_data(prof_name, y, m, d)
  local profs = CHRONICLE_DB[REALM][PLAYER]['profs']
  local p = profs and profs[prof_name]; if not p then return nil end
  local yt = p[y]; if not yt then return nil end
  local mt = yt[m]; if not mt then return nil end
  return mt[d]
end

-- Record a profession's skill level, stamping the day a new max was reached.
local function save_prof(prof_name, skillLvl)
  if not prof_name then return end
  local ts = time()
  local Y, m, d = ymd(ts)
  local prof = ensure_path(CHRONICLE_DB, REALM, PLAYER, 'profs', prof_name)
  if not prof['name'] then prof['name'] = prof_name end
  local day = ensure_path(prof, Y, m, d)
  local cur_skill = prof['cur_skill'] or 0
  if skillLvl > cur_skill then
    local rec = ensure_path(day, skillLvl)
    if not rec['ts'] then rec['ts'] = ts end
  end
  prof['cur_skill'] = skillLvl
end

-- The Classic skill window only exposes *localized* skill names, while the
-- modern GetProfessionInfo path stores canonical English names (via SKILL_LINES).
-- To keep both paths -- and the English-keyed profession buttons -- consistent
-- on any client locale, map the localized secondary-profession names back to
-- English using the localized name of each skill's base spell.
local PROF_SPELL = {
  Cooking       = 2550,
  ["First Aid"] = 3273,
  Fishing       = 7620,
}
local PROF_ALIASES = {}
if GetSpellInfo then
  for english, spellId in pairs(PROF_SPELL) do
    local localized = GetSpellInfo(spellId)
    if localized then PROF_ALIASES[localized] = english end
  end
end

local function canonical_prof(name)
  return PROF_ALIASES[name] or name
end
-- -------------------------------------------------------------------------

SLASH_CHRONICLE1 = "/chronicle"
SlashCmdList["CHRONICLE"] = function(msg)
  frame:Show()
  draw_time_played()
end

local scale = 1
local frameWidth = 720
local frameHeight = 550
frame = CreateFrame("Frame","ChronicleFrame",UIParent)
local texture = frame:CreateTexture()
frame:SetSize(frameWidth, frameHeight)
frame:SetPoint("CENTER")
texture:SetAllPoints()
texture:SetColorTexture(0.1, 0.1, 0.1, 1)
frame.background = texture;

-- start buttons
buttonQ = CreateFrame("Button", nil, frame)
buttonTP = CreateFrame("Button", nil, frame)
buttonLevels = CreateFrame("Button", nil, frame)
buttonFishing = CreateFrame("Button", nil, frame)
buttonFirstAid = CreateFrame("Button", nil, frame)
buttonGold = CreateFrame("Button", nil, frame)
buttonCooking = CreateFrame("Button", nil, frame)
buttonHKs = CreateFrame("Button", nil, frame)
-- end buttons

frame:ClearAllPoints()
frame:SetPoint("CENTER",UIParent)
frame:SetScale(scale)
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("TIME_PLAYED_MSG")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("PLAYER_LEAVING_WORLD")
frame:SetScript('OnEvent', function(self, event, ...) self[event](self, ...) end)
frame:Hide()

frameTitle = CreateFrame("Frame", "ChronicleFrameTitle", frame)
local titleTexture = frameTitle:CreateTexture()
frameTitle:SetSize(frameWidth, 24)
titleTexture:SetAllPoints()
titleTexture:SetColorTexture(0.2, 0.2, 0.2, 1)
frameTitle.background = titleTexture;
frameTitle:ClearAllPoints()
frameTitle:SetPoint("TOPLEFT",frame, "TOPLEFT", 0, 20)
frameTitle:SetScale(scale)
frameTitle:Show()

frameTitle.text = frameTitle:CreateFontString(nil, "ARTWORK")
frameTitle.text:SetFont("Fonts\\ARIALN.ttf", 14, "OUTLINE")
frameTitle.text:SetPoint("CENTER",0,0)
frameTitle.text:SetText("Chronicle")

chartTitle = CreateFrame("Frame", "ChronicleChartTitle", frame)
titleTexture = chartTitle:CreateTexture()
chartTitle:SetSize(GRAPH_WIDTH, 24)
titleTexture:SetAllPoints()
titleTexture:SetColorTexture(0.1, 0.1, 0.1, 1)
chartTitle.background = titleTexture;
chartTitle:ClearAllPoints()
chartTitle:SetPoint("TOPRIGHT", frame, "TOPRIGHT", 0, -5)
chartTitle:SetScale(scale)
chartTitle:Show()

chartTitle.text = chartTitle:CreateFontString(nil, "ARTWORK")
chartTitle.text:SetFont("Fonts\\ARIALN.ttf", 14, "OUTLINE")
chartTitle.text:SetPoint("CENTER",0,0)

curDate = CreateFrame("Frame", "CurDate", frame)
titleTexture = curDate:CreateTexture()
curDate:SetSize(70, 30)
titleTexture:SetAllPoints()
titleTexture:SetColorTexture(0.1, 0.1, 0.1, 1)
curDate.background = titleTexture;
curDate:ClearAllPoints()
curDate:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 5, 10)
curDate:SetScale(scale)
curDate:Show()
curDate.text = curDate:CreateFontString(nil, "ARTWORK")
curDate.text:SetFont("Fonts\\ARIALN.ttf", 14, "OUTLINE")
curDate.text:SetPoint("CENTER",0,0)

-- The chart lives in a horizontal ScrollFrame ("scroller"); the reusable
-- "content" frame is its scroll child. Days draw at an auto-fit column width
-- clamped to MIN_COL_WIDTH, so once there are more days than fit, content grows
-- wider than the viewport and the mouse wheel scrolls it. Object pools reuse
-- textures/fontstrings across redraws (frames/textures can't be destroyed in
-- WoW), so switching charts doesn't leak.
local scroller, content, slider
local zoom = 0      -- px/day for zoom: 0 = fit-all (default), nil = auto scroll view
local cur_col_width -- last drawn px/day, so the +/- buttons can step from it
local texPool, texUsed = {}, 0
local fsPool, fsUsed = {}, 0
-- Height reserved at the bottom of the chart area for the control bar.
local CONTROL_H = 20
local MAX_ZOOM = 24  -- max px per day (zoom-in cap)

-- Acquire a pooled texture; reset geometry so an un-sized one stays invisible.
local function chart_texture()
  texUsed = texUsed + 1
  local t = texPool[texUsed]
  if not t then
    t = content:CreateTexture()
    texPool[texUsed] = t
  end
  t:ClearAllPoints()
  t:SetSize(0, 0)
  t:Show()
  return t
end

-- Acquire a pooled fontstring.
local function chart_fontstring()
  fsUsed = fsUsed + 1
  local fs = fsPool[fsUsed]
  if not fs then
    fs = content:CreateFontString(nil, "ARTWORK")
    fsPool[fsUsed] = fs
  end
  fs:ClearAllPoints()
  fs:Show()
  return fs
end

-- Per-day column width in pixels. `zoom` (px/day) wins when set: it can go down
-- to "everything fits" (GRAPH_WIDTH/days) and up to MAX_ZOOM. When zoom is nil we
-- use the default auto-fit: fill the viewport, clamped to [MIN_COL_WIDTH .. one
-- that fills a MIN_CHART_DAYS window], so long histories start out scrollable.
local function chart_col_width(days)
  local fit = GRAPH_WIDTH / days
  local w
  if zoom then
    w = zoom
    if w < fit then w = fit end
    if w > MAX_ZOOM then w = MAX_ZOOM end
  else
    w = fit
    local maxw = GRAPH_WIDTH / MIN_CHART_DAYS
    if w > maxw then w = maxw end
    if w < MIN_COL_WIDTH then w = MIN_COL_WIDTH end
  end
  cur_col_width = w
  return w
end

-- Create the scroll frame + content child once, then rewind pools for a draw.
local function prepare_content()
  if not scroller then
    local view_h = frameHeight - 10 - CONTROL_H
    scroller = CreateFrame("ScrollFrame", nil, frame)
    scroller:SetSize(GRAPH_WIDTH, view_h)
    scroller:SetPoint("TOPLEFT", frame, "TOPLEFT", 110, -5)

    content = CreateFrame("Frame", nil, scroller)
    content:SetSize(GRAPH_WIDTH, view_h)
    scroller:SetScrollChild(content)

    -- status / count text, pinned to the viewport (does not scroll away)
    scroller.text = scroller:CreateFontString(nil, "ARTWORK")
    scroller.text:SetFont("Fonts\\ARIALN.ttf", 13)
    scroller.text:SetPoint("CENTER", 0, 0)

    -- Bottom control bar: zoom cluster on the left, scrollbar filling the rest.
    local function redraw() if current_draw then current_draw() end end
    local function ctl_button(text, x, w, onclick)
      local b = CreateFrame("Button", nil, frame)
      b:SetPoint("TOPLEFT", scroller, "BOTTOMLEFT", x, -2)
      b:SetText(text)
      b:SetScript("OnClick", onclick)
      setupButton(b)
      b:SetSize(w, CONTROL_H - 4)
      return b
    end
    ctl_button("Fit", 0, 34, function()   -- zoom out until everything fits
      zoom = 0
      redraw()
    end)
    ctl_button("-", 37, 22, function()     -- zoom out one step
      zoom = cur_col_width / 1.5
      redraw()
    end)
    ctl_button("+", 60, 22, function()     -- zoom in one step
      zoom = math.min(MAX_ZOOM, cur_col_width * 1.5)
      redraw()
    end)

    -- horizontal scrollbar; fills the bar to the right of the zoom cluster.
    slider = CreateFrame("Slider", nil, frame)
    slider:SetOrientation("HORIZONTAL")
    slider:SetPoint("TOPLEFT", scroller, "BOTTOMLEFT", 88, -2)
    slider:SetPoint("TOPRIGHT", scroller, "BOTTOMRIGHT", 0, -2)
    slider:SetHeight(CONTROL_H - 6)
    local track = slider:CreateTexture(nil, "BACKGROUND")
    track:SetAllPoints()
    track:SetColorTexture(0.15, 0.15, 0.15, 0.9)
    local thumb = slider:CreateTexture()
    thumb:SetColorTexture(0.6, 0.6, 0.6, 0.9)
    thumb:SetSize(48, CONTROL_H - 6)
    slider:SetThumbTexture(thumb)
    slider:SetValueStep(1)
    slider:SetScript("OnValueChanged", function(_, value)
      scroller:SetHorizontalScroll(value)
    end)
    slider:Hide()

    -- mouse wheel drives the slider, which drives the scroll (kept in sync).
    scroller:EnableMouseWheel(true)
    scroller:SetScript("OnMouseWheel", function(_, delta)
      slider:SetValue(slider:GetValue() - delta * 60)
    end)

    -- hover tooltip: map cursor x (relative to the scrolled content) to a day
    -- column and show its pre-built text. One handler, no per-bar frames.
    scroller:EnableMouse(true)
    scroller:SetScript("OnLeave", function(self)
      GameTooltip:Hide()
      self._hoverIdx = nil
    end)
    scroller:SetScript("OnUpdate", function(self)
      local cols, cw = content.cols, content.colWidth
      if not cols or not cw or cw <= 0 or not self:IsMouseOver() then
        if self._hoverIdx then GameTooltip:Hide(); self._hoverIdx = nil end
        return
      end
      local left = content:GetLeft()
      if not left then return end
      local mx = GetCursorPosition() / self:GetEffectiveScale()
      local idx = math.floor((mx - left) / cw) + 1
      local text = cols[idx]
      if not text then
        if self._hoverIdx then GameTooltip:Hide(); self._hoverIdx = nil end
        return
      end
      if idx ~= self._hoverIdx then
        self._hoverIdx = idx
        GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
        GameTooltip:SetText(text)
        GameTooltip:Show()
      end
    end)
  end
  for i = 1, texUsed do texPool[i]:Hide() end
  for i = 1, fsUsed do fsPool[i]:Hide() end
  texUsed, fsUsed = 0, 0
  scroller.text:SetText("")
  scroller._hoverIdx = nil
  content.cols = {}       -- per-column tooltip text, filled during the draw
  content.colWidth = nil  -- pixel width of one day column, for x -> column math
  scroller:Show()
  return content
end

-- Point the scrollbar at a freshly drawn canvas and jump to the most recent
-- (right) edge. Hides the bar when everything fits in the viewport.
local function apply_scroll(content_width)
  local range = math.max(0, content_width - GRAPH_WIDTH)
  slider:SetMinMaxValues(0, range)
  slider:SetValue(range)
  scroller:SetHorizontalScroll(range)
  if range > 0 then slider:Show() else slider:Hide() end
end

-- Format a single data value for a tooltip line, matching the chart's units.
local function format_value(v, valType)
  if valType == "time" then
    return math.floor(v / 3600 + 0.5).." h"
  elseif valType == "gold" then
    return math.floor(v / 10000 + 0.5).." g"
  else
    return tostring(math.floor(v + 0.5))
  end
end

-- Widen a chart's end timestamp so it always spans at least MIN_CHART_DAYS
-- columns from start_ts. Keeps a fresh install from drawing a single wide bar.
local function min_stop(start_ts, stop_ts)
  local floor_ts = start_ts + (MIN_CHART_DAYS - 1) * 86400
  if stop_ts < floor_ts then
    return floor_ts
  end
  return stop_ts
end

function setupButton(btn)
  btn:SetWidth(100)
  btn:SetHeight(24)
  btn:SetNormalFontObject("GameFontNormal")
  local ntex = btn:CreateTexture()
  ntex:SetTexture("Interface/Buttons/UI-Panel-Button-Up")
  ntex:SetTexCoord(0, 0.625, 0, 0.6875)
  ntex:SetAllPoints()
  btn:SetNormalTexture(ntex)

  local htex = btn:CreateTexture()
  htex:SetTexture("Interface/Buttons/UI-Panel-Button-Highlight")
  htex:SetTexCoord(0, 0.625, 0, 0.6875)
  htex:SetAllPoints()
  btn:SetHighlightTexture(htex)

  local ptex = btn:CreateTexture()
  ptex:SetTexture("Interface/Buttons/UI-Panel-Button-Down")
  ptex:SetTexCoord(0, 0.625, 0, 0.6875)
  ptex:SetAllPoints()
  btn:SetPushedTexture(ptex)
end

-- prevent show 'time played' msg in chat when it requested by addon
local requesting
local o = ChatFrame_DisplayTimePlayed
ChatFrame_DisplayTimePlayed = function(...)
  if requesting then
    requesting = false
    return
  end
  return o(...)
end

-- Ask the server for /played. This used to run every 3s inside the main ticker,
-- which spams the chat on modern clients (MoP+) where the message is printed
-- through a path the hook above no longer intercepts. "Time played" is a slowly
-- changing lifetime counter, so we only request it on login, on logout, and on a
-- slow timer -- enough to keep the time-played chart accurate.
function request_time_played()
  requesting = true
  RequestTimePlayed()
end

function saveLevelInfo()
  local player_level = UnitLevel("player")
  local timestamp = time()
  local dt = date('%Y-%m-%d %H:%M:%S', timestamp)
  local lvl = ensure_path(CHRONICLE_DB, REALM, PLAYER, 'levels', player_level)
  if not lvl['ding_at'] then
    lvl['ding_at'] = timestamp
  end
  if not lvl['ding_at_str'] then
    lvl['ding_at_str'] = dt
  end
end

function handle_prof_info()
  local prof1, prof2, archaeology, fishing, cooking, firstAid = GetProfessions()
  for _, prof_id in pairs({prof1, prof2, archaeology, fishing, cooking, firstAid}) do
    if prof_id then
      local _, _, skillLvl, _, _, _, skillLine = GetProfessionInfo(prof_id)
      save_prof(SKILL_LINES[skillLine], skillLvl)
    end
  end
end

-- Thanks to cocedrivers ( https://www.wowinterface.com/forums/member.php?u=199582 )
function handle_profs_classic()
  local section, primary, secondary, weapons, other = 0, {}, {}, {}, {}
  for i = 1, GetNumSkillLines() do
    local skillName, isHeader, _, skillRank, _, _, skillMaxRank = GetSkillLineInfo(i)
    if isHeader then
      section = section + 1
      if section == 2 then
        primary.n = skillName
      elseif section == 3 then
        secondary.n = skillName
      elseif section == 4 then
        weapons.n = skillName
      end
    else
      tinsert( section == 2 and primary or section == 3 and secondary or section == 4 and weapons or other,  {skillName,skillRank,skillMaxRank} )
    end
  end
  for i = 1, #secondary do
    save_prof(canonical_prof(secondary[i][1]), secondary[i][2])
  end
end

function handle_quests()
  today_data()["q_done"] = count_quests_completed()
end

function count_quests_completed()
  -- Fast path: one call returns every completed quest id.
  if CAPS.getAllCompletedQuests then
    return #CAPS.getAllCompletedQuests()
  end
  -- Fallback for clients without the bulk API: probe each quest id in turn.
  -- CAPS.isQuestCompleted resolves to C_QuestLog.IsQuestFlaggedCompleted on
  -- modern/Classic clients, or the global IsQuestFlaggedCompleted on old ones.
  local count = 0
  for i = 0, MAX_QUESTS_NUMBER - 1 do
    if CAPS.isQuestCompleted(i) then
      count = count + 1
    end
  end
  return count
end

-- One-time reconstruction of the achievement-points timeline from each
-- achievement's earned date, so the chart shows real history instead of only
-- the days recorded since the addon started collecting. Points earned before
-- the addon's start date (or without a date) fold into a baseline written on
-- the start day; the rest are placed on their earned day as a running total.
-- Returns true once it has run (caller sets the "done" flag); false if the
-- achievement data isn't loaded yet, so the caller retries on a later tick.
local function backfill_achievements()
  if not (GetCategoryList and GetCategoryNumAchievements and GetAchievementInfo) then
    return true  -- enumeration API absent: nothing to do, don't retry forever
  end
  local cats = GetCategoryList()
  if not cats or #cats == 0 then
    return false  -- achievement data not ready yet
  end
  local start_ts = CHRONICLE_DB[REALM][PLAYER]['start_ts']
  local baseline = 0   -- points earned before start_ts or with no date
  local perDay = {}    -- [dayTimestamp] = points earned that day
  for _, cat in ipairs(cats) do
    local n = GetCategoryNumAchievements(cat) or 0
    for i = 1, n do
      local id, _, points, completed, month, day, year = GetAchievementInfo(cat, i)
      if id and completed and points and points > 0 then
        if year and year > 0 and month and month > 0 and day and day > 0 then
          local fy = year < 100 and (2000 + year) or year
          local ts = time({ year = fy, month = month, day = day, hour = 12 })
          if ts < start_ts then
            baseline = baseline + points
          else
            perDay[ts] = (perDay[ts] or 0) + points
          end
        else
          baseline = baseline + points
        end
      end
    end
  end
  -- Baseline on the start day, then a running total on each day something was
  -- earned. Gaps between them are filled by the chart's carry-forward.
  local sy, sm, sd = ymd(start_ts)
  ensure_path(CHRONICLE_DB, REALM, PLAYER, 'data', sy, sm, sd)['achievs'] = baseline
  local days = {}
  for ts in pairs(perDay) do days[#days + 1] = ts end
  table.sort(days)
  local cumulative = baseline
  for _, ts in ipairs(days) do
    cumulative = cumulative + perDay[ts]
    local y, m, d = ymd(ts)
    ensure_path(CHRONICLE_DB, REALM, PLAYER, 'data', y, m, d)['achievs'] = cumulative
  end
  return true
end

-- Collect once every 10s. This was 3s, which was needlessly aggressive: none
-- of these values change faster than a person can act, and today_played / the
-- clock / the midnight rollover are computed from wall-clock time, not from the
-- tick count, so a longer interval doesn't affect their accuracy.
C_Timer.NewTicker(10, function()
  local ts = time()
  YEAR = date('%Y', ts)
  MONTH = date('%m', ts)
  DAY = date('%d', ts)

  handle_date_change()
  handle_today_played()
  handle_today_hks()
  saveLevelInfo()
  if CAPS.professions == "modern" then
    handle_prof_info()
  else
    handle_profs_classic()
  end
  if CAPS.achievements then
    handle_achievements()
    -- Backfill the historical timeline once, retrying until the data is ready.
    if not CHRONICLE_DB[REALM][PLAYER]['achievs_backfilled']
        and backfill_achievements() then
      CHRONICLE_DB[REALM][PLAYER]['achievs_backfilled'] = true
    end
  end
  handle_quests()
  count_hk_total()
  handle_money()
  curDate.text:SetText(get_date().."\n"..get_time())
end)

-- Refresh the lifetime "time played" value occasionally during long sessions.
C_Timer.NewTicker(60, request_time_played)

function frame:TIME_PLAYED_MSG(timePlayed, timePlayedAtLevel)
  local player_level = UnitLevel("player")
  LATEST_TIME_PLAYED = timePlayed
  local t = today_data()
  t["time_played"] = timePlayed
  t["time_played_at_level"] = timePlayedAtLevel
  t["level"] = player_level
end

-- Capture time played on login and on logout/zone changes so the chart stays
-- accurate without polling every few seconds.
function frame:PLAYER_ENTERING_WORLD()
  request_time_played()
end

function frame:PLAYER_LEAVING_WORLD()
  request_time_played()
end

function frame:ADDON_LOADED(addon)
  -- ADDON_LOADED fires once per loaded addon; only initialise for ours, and
  -- only once (otherwise the buttons created below stack up as duplicates).
  if addon ~= "Chronicle" then return end
  frame:UnregisterEvent("ADDON_LOADED")
  REALM = GetRealmName();
  PLAYER = UnitName("player");
  init_db()
  init_today_hks()
  if not CHRONICLE_DB[REALM][PLAYER]['start_ts'] then
    CHRONICLE_DB[REALM][PLAYER]['start_ts'] = time()
  end
  -- start buttons
  local btn_vpos = -5
  local btn_vpos_offset = 25
  buttonTP:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
  buttonTP:SetText("Time played")
  buttonTP:SetScript("OnClick", function()
    draw_time_played()
  end)
  setupButton(buttonTP)
  btn_vpos = btn_vpos - btn_vpos_offset
  buttonLevels:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
  buttonLevels:SetText("Levels")
  buttonLevels:SetScript("OnClick", function()
    draw_levels()
  end)
  setupButton(buttonLevels)
  btn_vpos = btn_vpos - btn_vpos_offset
  buttonQ:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
  buttonQ:SetText("Quests")
  buttonQ:SetScript("OnClick", function()
    local cnt = count_quests_completed()
    prepare_content()
    scroller.text:SetText("Total quests completed: "..cnt)
    draw_quests_done()
  end)
  setupButton(buttonQ)
  btn_vpos = btn_vpos - btn_vpos_offset
  buttonGold:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
  buttonGold:SetText("Gold")
  buttonGold:SetScript("OnClick", function()
    draw_gold()
  end)
  setupButton(buttonGold)

  btn_vpos = btn_vpos - btn_vpos_offset
  buttonHKs:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
  buttonHKs:SetText("HKs")
  buttonHKs:SetScript("OnClick", function()
    draw_hks()
  end)
  setupButton(buttonHKs)

  -- Achievements exist only from WotLK onward, so the button appears only there.
  if CAPS.achievements then
    btn_vpos = btn_vpos - btn_vpos_offset
    local buttonAchievs = CreateFrame("Button", nil, frame)
    buttonAchievs:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
    buttonAchievs:SetText("Achievements")
    buttonAchievs:SetScript("OnClick", function()
      draw_achievs()
    end)
    setupButton(buttonAchievs)
  end

  btn_vpos = btn_vpos - btn_vpos_offset

  local closeButton = CreateFrame("Button", nil, frameTitle)
  closeButton:SetPoint("TOPRIGHT", frameTitle, -2, 0)
  closeButton:SetText("x")
  closeButton:SetScript("OnClick", function()
    frame:Hide()
  end)
  setupButton(closeButton)
  closeButton:SetWidth(25)

  if CHRONICLE_DB[REALM][PLAYER]['profs'] then
    if CHRONICLE_DB[REALM][PLAYER]['profs']['Cooking'] then
      btn_vpos = btn_vpos - btn_vpos_offset
      buttonCooking:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
      buttonCooking:SetText("Cooking")
      buttonCooking:SetScript("OnClick", function()
        draw_prof("Cooking")
      end)
      setupButton(buttonCooking)
    end
    if CHRONICLE_DB[REALM][PLAYER]['profs']['Fishing'] then
      btn_vpos = btn_vpos - btn_vpos_offset
      buttonFishing:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
      buttonFishing:SetText("Fishing")
      buttonFishing:SetScript("OnClick", function()
        draw_prof("Fishing")
      end)
      setupButton(buttonFishing)
    end
    if CHRONICLE_DB[REALM][PLAYER]['profs']['First Aid'] then
      btn_vpos = btn_vpos - btn_vpos_offset
      buttonFirstAid:SetPoint("TOPLEFT", frame, "TOPLEFT", 5, btn_vpos)
      buttonFirstAid:SetText("First Aid")
      buttonFirstAid:SetScript("OnClick", function()
        draw_prof("First Aid")
      end)
      setupButton(buttonFirstAid)
    end
  end
  -- end buttons
end

function handle_money()
  today_data()['money'] = GetMoney()
end

function handle_achievements()
  today_data()['achievs'] = GetTotalAchievementPoints()
end

function init_db()
  YEAR, MONTH, DAY = ymd(time())
  ensure_path(CHRONICLE_DB, REALM, PLAYER, 'data', YEAR, MONTH, DAY)
end

function handle_date_change()
  local day = date('%d', time())
  if day ~= LOGGED_DAY then
    init_db()
    init_today_hks()
    init_today_played()
    LOGGED_DAY = day
  end
end

function init_today_played()
  LOGGED_TS = time()
  local t = today_data()
  if not t['today_played'] then
    t['today_played'] = 0
  end
  LOGGED_PLAYED_TODAY = t['today_played']
end

function init_today_hks()
  local honorableKills, dishonorableKills, highestRank = GetPVPLifetimeStats()
  LOGGED_HKS_ALL = honorableKills
  local t = today_data()
  if not t['today_hks'] then
    t['today_hks'] = 0
  end
  LOGGED_HKS_TODAY = t['today_hks']
end

function handle_today_played()
  local cur_ts = time()
  today_data()['today_played'] = cur_ts - LOGGED_TS + LOGGED_PLAYED_TODAY
end

function handle_today_hks()
  local honorableKills, dishonorableKills, highestRank = GetPVPLifetimeStats()
  today_data()['today_hks'] = honorableKills - LOGGED_HKS_ALL + LOGGED_HKS_TODAY
end

function count_hk_total()
  local honorableKills, dishonorableKills, highestRank = GetPVPLifetimeStats()
  today_data()['hk_total'] = honorableKills
end

-- Generic day-series bar chart for a numeric field in the daily data table.
-- opts fields:
--   title             -- window title
--   valType           -- grid-label mode passed to draw_grid_lines
--   label(maxVal)     -- returns the chart-title string
--   stopTs(start_ts)  -- returns the last timestamp to plot
--   requireTimePlayed -- if true, show "not ready" until /played has arrived
local function draw_chart(field, opts)
  frameTitle.text:SetText(opts.title)
  local MAX_VAL = get_max_val(field)
  chartTitle.text:SetText(opts.label(MAX_VAL))
  local height_mod = MAX_GRAPH_HEIGHT / MAX_VAL
  prepare_content()
  if opts.requireTimePlayed and not LATEST_TIME_PLAYED then
    scroller.text:SetText("Data is not ready yet. Please wait couple of seconds and try again")
    return
  end
  local start_ts = CHRONICLE_DB[REALM][PLAYER]['start_ts']
  local stop_ts = min_stop(start_ts, opts.stopTs(start_ts))
  local days = math.floor((stop_ts - start_ts) / 86400) + 1
  local col_width = chart_col_width(days)
  local content_width = math.max(days * col_width, GRAPH_WIDTH)
  content:SetWidth(content_width)
  content.colWidth = col_width
  draw_grid_lines(MAX_VAL, opts.valType, start_ts, days, col_width, content_width)
  local perc_use = nil
  local t = start_ts
  for di = 0, days - 1 do
    local line = chart_texture()
    line:SetDrawLayer("ARTWORK")
    local y, m, d = ymd(t)
    local tp = day_value(y, m, d, field)
    if tp then
      perc_use = tp * height_mod  -- carry the latest value forward across gaps
    end
    -- Opaque = a day the character actually played (has a today_played record);
    -- translucent = a no-play day, shown at the carried-forward height. This is
    -- decoupled from the metric's own value, so e.g. the achievements chart still
    -- marks played/idle days even though its value only changes on earn days.
    local played = day_value(y, m, d, 'today_played') ~= nil
    line:SetColorTexture(0.8, 0.8, 0.8, played and 0.9 or 0.3)
    if perc_use then
      line:SetSize(col_width, perc_use)
      line:SetPoint("BOTTOMLEFT", content, di * col_width, 10)
      content.cols[di + 1] =
        date('%Y.%m.%d', t)..": "..(tp and format_value(tp, opts.valType) or "-")
    end
    t = t + 86400
  end
  apply_scroll(content_width)
end

function draw_time_played()
  current_draw = draw_time_played
  draw_chart('time_played', {
    title = "Chronicle - Time played",
    valType = "time",
    requireTimePlayed = true,
    label = function(v) return math.floor(v / 3600 + 0.5).." hours played" end,
    stopTs = function() return time() end,
  })
end

function draw_levels()
  current_draw = draw_levels
  draw_chart('level', {
    title = "Chronicle - Levels",
    valType = "level",
    label = function(v) return "Level "..v end,
    stopTs = function() return time() end,
  })
end

function draw_quests_done()
  current_draw = draw_quests_done
  draw_chart('q_done', {
    title = "Chronicle - Quests",
    valType = "quests",
    label = function(v) return v.." quests done" end,
    stopTs = function() return time() + 86400 end,
  })
end

function draw_gold()
  current_draw = draw_gold
  draw_chart('money', {
    title = "Chronicle - Gold",
    valType = "gold",
    label = function(v) return "Maximum gold amount - "..math.floor(v / 10000 + 0.5) end,
    stopTs = function() return time() end,
  })
end

function draw_achievs()
  current_draw = draw_achievs
  draw_chart('achievs', {
    title = "Chronicle - Achievements",
    valType = "achievs",
    label = function(v) return v.." achievents" end,
    stopTs = function() return time() end,
  })
end

function draw_hks()
  current_draw = draw_hks
  draw_chart('hk_total', {
    title = "Chronicle - Honorable kills",
    valType = "hk_total",
    label = function(v) return "Total honorable kills - "..v end,
    stopTs = function() return time() end,
  })
end

function draw_prof(prof_name_en)
  current_draw = function() draw_prof(prof_name_en) end
  frameTitle.text:SetText("Chronicle - Professions")
  chartTitle.text:SetText(prof_name_en)
  prepare_content()
  if not LATEST_TIME_PLAYED then
    scroller.text:SetText("Data is not ready yet. Please wait couple of seconds and try again")
    return
  end
  local cur_skill = 0
  local start_ts = CHRONICLE_DB[REALM][PLAYER]['start_ts']
  local stop_ts = time()
  local keep_going = true
  -- skip forward to the first day that has any profession data
  while (start_ts <= stop_ts) and keep_going do
    local l_year, l_month, l_day = ymd(start_ts)
    local dday = prof_day_data(prof_name_en, l_year, l_month, l_day)
    if dday then
      for a, b in pairs(dday) do
        keep_going = false
        break
      end
    end
    if keep_going then
      start_ts = start_ts + 86400
    end
  end
  stop_ts = min_stop(start_ts, stop_ts)
  local days = math.floor((stop_ts - start_ts) / 86400) + 1
  local col_width = chart_col_width(days)
  local content_width = math.max(days * col_width, GRAPH_WIDTH)
  content:SetWidth(content_width)
  content.colWidth = col_width
  draw_grid_lines(MAX_PROF_SKILL, "prof", start_ts, days, col_width, content_width)
  local t = start_ts
  for di = 0, days - 1 do
    local line = chart_texture()
    line:SetDrawLayer("ARTWORK")
    local l_year, l_month, l_day = ymd(t)
    local dday = prof_day_data(prof_name_en, l_year, l_month, l_day)
    if dday then
      for a, b in pairs(dday) do
        if a > cur_skill then
          cur_skill = a
        end
      end
    end
    -- Opaque = a day the character played (has a today_played record), matching
    -- the other charts; the skill value itself is carried forward across gaps.
    local played = day_value(l_year, l_month, l_day, 'today_played') ~= nil
    line:SetColorTexture(0.8, 0.8, 0.8, played and 0.9 or 0.3)
    local perc = cur_skill / MAX_PROF_SKILL * 100
    local line_h = MAX_GRAPH_HEIGHT / 100 * perc
    line:SetSize(col_width, line_h)
    line:SetPoint("BOTTOMLEFT", content, di * col_width, 10)
    content.cols[di + 1] = date('%Y.%m.%d', t)..": "..cur_skill
    t = t + 86400
  end
  apply_scroll(content_width)
end

function get_max_val(name)
  local max_val = 0
  local start_ts = CHRONICLE_DB[REALM][PLAYER]['start_ts']
  local stop_ts = time() + 86400
  while start_ts <= stop_ts do
    local y, m, d = ymd(start_ts)
    local tp = day_value(y, m, d, name)
    if tp and tp > max_val then
      max_val = tp
    end
    start_ts = start_ts + 86400
  end
  if name == 'time_played' then
    if max_val < 36000 then
      max_val = 36000
    end
  else
    if max_val < 10 then
      max_val = 10
    end
  end
  return max_val
end

function draw_grid_lines(max_val, val_type, start_ts, days, col_width, content_width)
  -- Horizontal value lines span the whole canvas; their value labels sit at the
  -- left edge (they scroll out of view -- hover a bar for exact values instead).
  local v = 0
  while v <= 10 do
    local cur_val = max_val / 10 * v
    if val_type == "time" then
      cur_val = math.floor(cur_val / 3600 + 0.5)
      cur_val = cur_val.." hours"
    elseif val_type == "gold" then
      cur_val = math.floor(cur_val / 10000 + 0.5)
      cur_val = cur_val.." gold"
    else
      cur_val = math.floor(cur_val + 0.5)
    end
    local v_line = chart_texture()
    v_line:SetDrawLayer("BACKGROUND")
    v_line:SetColorTexture(0.8, 0.8, 0.8, 0.6)
    v_line:SetSize(content_width, 1)
    v_line:SetPoint("BOTTOMLEFT", content, 0, v*50+10)
    if v > 0 then
      local lbl = chart_fontstring()
      lbl:SetFont("Fonts\\ARIALN.ttf", 12, "OUTLINE")
      lbl:SetPoint("BOTTOMLEFT", content, 3, v*50+5)
      lbl:SetText(cur_val)
    end
    v = v + 1
  end
  -- Vertical date lines every ~100px, labelled with that column's date. They
  -- scroll with the bars, so the axis stays correct at any scroll position.
  local grid_days = math.max(1, math.ceil(100 / col_width))
  local di = grid_days
  while di < days do
    local x = di * col_width
    local h_line = chart_texture()
    h_line:SetDrawLayer("BACKGROUND")
    h_line:SetColorTexture(0.8, 0.8, 0.8, 0.6)
    h_line:SetSize(1, MAX_GRAPH_HEIGHT)
    h_line:SetPoint("BOTTOMLEFT", content, x, 10)
    local lbl = chart_fontstring()
    lbl:SetFont("Fonts\\ARIALN.ttf", 12, "OUTLINE")
    lbl:SetPoint("BOTTOMLEFT", content, x - 22, 10)
    lbl:SetText(date('%Y.%m.%d', start_ts + di * 86400))
    di = di + grid_days
  end
end

function get_date()
  local timestamp = time()
  local dt = date('%Y.%m.%d', timestamp)
  return dt
end

function get_time()
  local timestamp = time()
  local dt = date('%H:%M', timestamp)
  return dt
end
