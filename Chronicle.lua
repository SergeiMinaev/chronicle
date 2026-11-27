-- CHRONICLE_DB is the only intentional global: it is the SavedVariable declared
-- in the .toc, so WoW must be able to find it by name in the global environment.
-- Everything else in this file is file-local to avoid polluting the shared
-- addon namespace (and colliding with other addons).
CHRONICLE_DB = {}

local addonName = ...
local IS_FOREVER = C_AddOns and C_AddOns.GetAddOnMetadata
  and C_AddOns.GetAddOnMetadata(addonName, "X-Chronicle-Client") == "Forever"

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
-- Set of real profession names, used to filter out non-professions (Riding,
-- class skill lines like "Warrior - General", ...) that older data or the
-- Classic skill-window scan may have captured.
local IS_PROFESSION = {}
for _, name in pairs(SKILL_LINES) do IS_PROFESSION[name] = true end
-- Secondary professions, listed apart from the primary ones in the UI.
local SECONDARY_PROF = {
  Cooking = true, ["First Aid"] = true, Fishing = true, Archaeology = true,
}
local MAX_QUESTS_NUMBER = 70000
local GRAPH_LEFT, AXIS_WIDTH = 170, 64
local PANEL_WIDTH, MAX_GRAPH_HEIGHT = 670, 304
local GRAPH_WIDTH = PANEL_WIDTH - AXIS_WIDTH - (IS_FOREVER and 10 or 0)
local MAX_BAR_WIDTH = 28
local SIDEBAR_INSET = 8
local PANEL_TOP, PANEL_BOTTOM = 55, 20
local SIDEBAR_LEFT = 14
local PORTRAIT_FOOTER_HEIGHT = 58

-- Mutable session state, re-initialised at 00:00 / on login.
local LOGGED_HKS_ALL       -- all HKs counted at the start of the session
local LOGGED_HKS_TODAY     -- 'today_hks' at the start of the session
local LOGGED_TS
local LOGGED_PLAYED_TODAY
local LOGGED_DAY           -- DAY at the start of the session
local YEAR, MONTH, DAY
local REALM, PLAYER
-- Feature-detect the APIs shared by the different client branches.
local CAPS = {
  -- Retail exposes GetProfessions; Classic-line clients use skill lines.
  professions = GetProfessions and "modern" or "skilllines",
  -- Forever exposes the function but has Legacy Challenges, not achievements.
  achievements = not IS_FOREVER and GetTotalAchievementPoints ~= nil,
  -- C_QuestLog namespace on modern/Classic clients, global on very old ones.
  isQuestCompleted = (C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted)
    or IsQuestFlaggedCompleted,
  -- Bulk API: returns a list of every completed quest id in one call. When
  -- present we count via #list instead of probing every id individually.
  getAllCompletedQuests = C_QuestLog and C_QuestLog.GetAllCompletedQuestIDs,
}

-- Forward declarations: everything below is file-local. These are declared up
-- front so closures (slash handler, timers, event handlers) and mutually
-- recursive functions can all reference each other regardless of definition
-- order. `function foo()` then assigns to the local, not to a global.
local frame
local buttonQ, buttonTP, buttonLevels, buttonGold, buttonHKs
local frameTitle, chartTitle, curDate
local current_draw  -- re-invokes the chart currently on screen (for zoom/redraw)
local setupButton, request_time_played, saveLevelInfo
local handle_prof_info, handle_profs_classic, handle_quests, count_quests_completed
local handle_money, handle_achievements, init_db, handle_date_change
local init_today_played, init_today_hks, handle_today_played, handle_today_hks
local count_hk_total
local draw_time_played, draw_quests_done, draw_gold, draw_achievs, draw_hks, draw_prof, draw_levels
local draw_grid_lines, get_date, get_time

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
  if not PLAYER then return end
  frame:Show()
  draw_time_played()
end

local scale = 1
local frameWidth = 856
local frameHeight = IS_FOREVER and 474 or 466
frame = CreateFrame("Frame", "ChronicleFrame", UIParent, IS_FOREVER and "PortraitFrameTemplate" or nil)
frame:SetSize(frameWidth, frameHeight)
if IS_FOREVER then
  frame:SetFrameStrata("DIALOG")
  frame:SetTitle("Chronicle")
  frame:SetPortraitToAsset("Interface\\Icons\\INV_Misc_Book_09")
  frame.CloseButton:SetScript("OnClick", function() frame:Hide() end)
else
  local texture = frame:CreateTexture(nil, "BACKGROUND")
  texture:SetAllPoints()
  texture:SetColorTexture(0.125, 0.108, 0.091, 1)
end

frame:ClearAllPoints()
frame:SetPoint("CENTER",UIParent)
frame:SetScale(scale)
frame:SetMovable(true)
frame:SetClampedToScreen(true)
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("TIME_PLAYED_MSG")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("PLAYER_LEAVING_WORLD")
frame:SetScript('OnEvent', function(self, event, ...) self[event](self, ...) end)
frame:Hide()

if IS_FOREVER then
  frameTitle = frame.TitleContainer
else
  frameTitle = CreateFrame("Frame", "ChronicleFrameTitle", frame)
  local titleTexture = frameTitle:CreateTexture(nil, "BACKGROUND")
  frameTitle:SetSize(frameWidth, 24)
  titleTexture:SetAllPoints()
  titleTexture:SetColorTexture(0.19, 0.15, 0.11, 1)
  frameTitle:SetPoint("TOPLEFT", frame, "TOPLEFT", 0, 0)
  local title = frameTitle:CreateFontString(nil, "ARTWORK")
  title:SetFont("Fonts\\ARIALN.ttf", 14, "OUTLINE")
  title:SetPoint("LEFT", 12, 0)
  title:SetTextColor(0.93, 0.83, 0.62)
  title:SetText("Chronicle")
end

local dragging
local function stop_drag()
  if not dragging then return end
  dragging = false
  frame:StopMovingOrSizing()
  -- StartMoving marks the frame as user-placed; keep its position session-only.
  frame:SetUserPlaced(false)
end
frameTitle:EnableMouse(true)
frameTitle:RegisterForDrag("LeftButton")
frameTitle:SetScript("OnDragStart", function()
  frame:StartMoving()
  dragging = true
end)
frameTitle:SetScript("OnDragStop", stop_drag)
frame:HookScript("OnHide", stop_drag)

chartTitle = CreateFrame("Frame", "ChronicleChartTitle", frame)
if IS_FOREVER then
  chartTitle:SetSize(PANEL_WIDTH - 20, 28)
  chartTitle:SetPoint("TOPLEFT", frame, "TOPLEFT", GRAPH_LEFT + 10, -PANEL_TOP - 6)
  chartTitle:SetFrameLevel(frame:GetFrameLevel() + 3)
else
  local titleTexture = chartTitle:CreateTexture(nil, "BACKGROUND")
  chartTitle:SetSize(AXIS_WIDTH + GRAPH_WIDTH, 28)
  titleTexture:SetAllPoints()
  titleTexture:SetColorTexture(0.125, 0.108, 0.091, 1)
  chartTitle:SetPoint("TOPLEFT", frame, "TOPLEFT", GRAPH_LEFT, -27)
end

chartTitle.text = chartTitle:CreateFontString(nil, "ARTWORK")
chartTitle.text:SetFont("Fonts\\ARIALN.ttf", 14, "OUTLINE")
chartTitle.text:SetPoint("RIGHT", -5, 0)
chartTitle.text:SetTextColor(0.94, 0.8, 0.51)
local sectionTitle = chartTitle:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
sectionTitle:SetPoint("LEFT", 6, 0)

local sidebar = frame
local refresh_character
local footerDate
local function refresh_footer_date()
  footerDate:SetText(date("%d %b %Y"))
end
if IS_FOREVER then
  sidebar = CreateFrame("Frame", nil, frame, "InsetFrameTemplate")
  sidebar:SetPoint("TOPLEFT", frame, "TOPLEFT", SIDEBAR_LEFT, -PANEL_TOP)
  sidebar:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", SIDEBAR_LEFT, PANEL_BOTTOM)
  sidebar:SetWidth(GRAPH_LEFT - SIDEBAR_LEFT - 8)

  footerDate = frame:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
  footerDate:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", SIDEBAR_LEFT + 4, 6)

  local card = CreateFrame("Frame", nil, sidebar)
  card:SetPoint("BOTTOMLEFT", SIDEBAR_INSET, 10)
  card:SetSize(132, 48)
  local divider = card:CreateTexture(nil, "BORDER")
  divider:SetPoint("TOPLEFT")
  divider:SetSize(132, 1)
  divider:SetColorTexture(0.78, 0.64, 0.42, 0.30)
  local portrait = card:CreateTexture(nil, "ARTWORK")
  portrait:SetPoint("BOTTOMLEFT")
  portrait:SetSize(40, 40)
  local function character_text(font, y)
    local label = card:CreateFontString(nil, "ARTWORK", font)
    label:SetPoint("TOPLEFT", 47, y)
    label:SetWidth(85)
    label:SetJustifyH("LEFT")
    label:SetWordWrap(false)
    return label
  end
  local name = character_text("GameFontNormal", -7)
  local class = character_text("GameFontHighlightSmall", -22)
  local level = character_text("GameFontHighlightSmall", -35)
  refresh_character = function(newLevel)
    local playerClass, classFile = UnitClass("player")
    local playerLevel = newLevel or UnitLevel("player")
    SetPortraitTexture(portrait, "player")
    name:SetText(UnitName("player") or "")
    class:SetText(playerClass or "")
    level:SetText(playerLevel and playerLevel > 0 and (LEVEL or "Level").." "..playerLevel or "")
    local color = RAID_CLASS_COLORS and RAID_CLASS_COLORS[classFile]
    if color then class:SetTextColor(color.r, color.g, color.b) end
  end
  frame:RegisterUnitEvent("UNIT_PORTRAIT_UPDATE", "player")
  frame:RegisterEvent("PLAYER_LEVEL_UP")
  frame:HookScript("OnShow", function()
    refresh_character()
    refresh_footer_date()
  end)
else
  local sidebarBg = frame:CreateTexture(nil, "BACKGROUND", nil, 1)
  sidebarBg:SetPoint("TOPLEFT", frame, "TOPLEFT", 0, -24)
  sidebarBg:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 0, 0)
  sidebarBg:SetWidth(GRAPH_LEFT - 8)
  sidebarBg:SetColorTexture(0.145, 0.125, 0.105, 1)

  curDate = CreateFrame("Frame", "CurDate", frame)
  curDate:SetSize(70, 30)
  curDate:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", SIDEBAR_INSET, 10)
  curDate.text = curDate:CreateFontString(nil, "ARTWORK")
  curDate.text:SetFont("Fonts\\ARIALN.ttf", 14, "OUTLINE")
  curDate.text:SetPoint("LEFT")
  curDate.text:SetJustifyH("LEFT")
end

local function create_button(parent)
  return CreateFrame("Button", nil, parent, IS_FOREVER and "UIPanelButtonTemplate" or nil)
end

buttonQ, buttonTP = create_button(sidebar), create_button(sidebar)
buttonLevels, buttonGold, buttonHKs = create_button(sidebar), create_button(sidebar), create_button(sidebar)

-- The chart lives in a horizontal ScrollFrame ("scroller"); the reusable
-- "content" frame is its scroll child. Fit shows the whole date range; zoom
-- can grow the canvas wider than the viewport. All sections share the renderer
-- and its texture/font pools, controls, and view state.
local scroller, content, slider, chartPane, chartRange
local plotTitle, referenceLabel, dailyButton, totalButton, rangeLabel, fitButton
local chartView = { daily = false, zoom = 0 }
local chartStartDay, settingScroll
local cur_col_width -- last drawn px/day, so the +/- buttons can step from it
local texPool, texUsed = {}, 0
local fsPool, fsUsed = {}, 0
local yLabels = {}
-- Height reserved at the bottom of the chart area for the control bar.
local CONTROL_H = 20
local MAX_ZOOM = 96  -- max px per day when zooming in
local X_AXIS_H = 26
local PLOT_TOP = X_AXIS_H + MAX_GRAPH_HEIGHT - 14
local REFERENCE_H = 55
local DAILY_BASE = X_AXIS_H + REFERENCE_H + 29
local HISTORY_HEIGHT = frameHeight
local sidebar_height = 0
local activeButton
local navByDraw = {}

local function select_section(title, draw, button)
  local selected = button or navByDraw[draw]
  if activeButton ~= selected then
    if activeButton then activeButton:UnlockHighlight() end
    activeButton = selected
    if activeButton then activeButton:LockHighlight() end
  end
  sectionTitle:SetText(title)
end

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

local function chart_col_width(days)
  cur_col_width = math.max(GRAPH_WIDTH / days, chartView.zoom)
  return cur_col_width
end

local summary = CreateFrame("Frame", nil, frame, IS_FOREVER and "InsetFrameTemplate" or nil)
if IS_FOREVER then
  summary:SetPoint("TOPLEFT", frame, "TOPLEFT", GRAPH_LEFT, -PANEL_TOP)
  summary:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", GRAPH_LEFT + PANEL_WIDTH - frameWidth, PANEL_BOTTOM)
else
  summary:SetPoint("TOPLEFT", chartTitle, "BOTTOMLEFT", 0, -12)
  summary:SetSize(PANEL_WIDTH, 150)
end
summary:Hide()
local summaryFields = {}
for i = 1, 2 do
  local cell = CreateFrame("Frame", nil, summary)
  cell:SetPoint("TOPLEFT", (i - 1) * PANEL_WIDTH / 2 + (IS_FOREVER and 4 or 0), IS_FOREVER and -45 or 0)
  cell:SetSize(PANEL_WIDTH / 2, 68)
  if not IS_FOREVER then
    local bg = cell:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.18, 0.145, 0.11, 1)
    local divider = cell:CreateTexture(nil, "ARTWORK")
    divider:SetPoint("TOPRIGHT")
    divider:SetPoint("BOTTOMRIGHT")
    divider:SetWidth(1)
    divider:SetColorTexture(0.36, 0.29, 0.21, 1)
  end
  cell.value = cell:CreateFontString(nil, "ARTWORK", "GameFontNormalHuge")
  cell.value:SetPoint("TOPLEFT", 12, -9)
  cell.label = cell:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
  cell.label:SetPoint("TOPLEFT", cell.value, "BOTTOMLEFT", 0, -5)
  summaryFields[i] = cell
end
local summaryNote = summary:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
summaryNote:SetPoint("TOPLEFT", IS_FOREVER and 16 or 4, IS_FOREVER and -125 or -84)
summaryNote:SetJustifyH("LEFT")

local function show_summary(label, value, label2, value2, note)
  if chartPane then chartPane:Hide() end
  if curDate then curDate:Hide() end
  chartTitle.text:SetText(IS_FOREVER and "" or date("%d %b %Y"))
  frame:SetHeight(math.max(IS_FOREVER and 337 or 280, sidebar_height))
  summaryFields[1].label:SetText(label)
  summaryFields[1].value:SetText(value)
  summaryFields[2]:SetShown(label2 ~= nil)
  summaryFields[2].label:SetText(label2 or "")
  summaryFields[2].value:SetText(value2 or "")
  summaryNote:SetText(note)
  summary:Show()
end

-- Create the scroll frame + content child once, then rewind pools for a draw.
local function prepare_content(showDaily)
  summary:Hide()
  if curDate then curDate:Show() end
  frame:SetHeight(math.max(HISTORY_HEIGHT, sidebar_height))
  if not scroller then
    local view_h = MAX_GRAPH_HEIGHT + X_AXIS_H + 8
    chartPane = CreateFrame("Frame", nil, frame, IS_FOREVER and "InsetFrameTemplate" or nil)
    if IS_FOREVER then
      chartPane:SetPoint("TOPLEFT", frame, "TOPLEFT", GRAPH_LEFT, -PANEL_TOP)
      chartPane:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", GRAPH_LEFT + PANEL_WIDTH - frameWidth, PANEL_BOTTOM)
    else
      chartPane:SetPoint("TOPLEFT", chartTitle, "BOTTOMLEFT", 0, -8)
      chartPane:SetSize(PANEL_WIDTH, view_h + CONTROL_H)
      local bg = chartPane:CreateTexture(nil, "BACKGROUND")
      bg:SetPoint("TOPLEFT")
      bg:SetSize(PANEL_WIDTH, view_h)
      bg:SetColorTexture(0.095, 0.082, 0.071, 1)
    end
    scroller = CreateFrame("ScrollFrame", nil, chartPane)
    scroller:SetSize(GRAPH_WIDTH, view_h)
    scroller:SetPoint("TOPLEFT", AXIS_WIDTH, IS_FOREVER and -38 or 0)

    local plotBackdrop = chartPane:CreateTexture(nil, "BACKGROUND", nil, 1)
    plotBackdrop:SetAllPoints(scroller)
    plotBackdrop:SetColorTexture(0.080, 0.072, 0.063, 0.96)
    local axis = chartPane:CreateTexture(nil, "ARTWORK")
    axis:SetPoint("BOTTOMRIGHT", scroller, "BOTTOMLEFT", 0, X_AXIS_H)
    axis:SetSize(1, PLOT_TOP - X_AXIS_H)
    axis:SetColorTexture(0.36, 0.29, 0.21, 0.9)

    plotTitle = chartPane:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    plotTitle:SetPoint("BOTTOMLEFT", scroller, "BOTTOMLEFT", 4, PLOT_TOP + 3)
    rangeLabel = chartPane:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    rangeLabel:SetPoint("BOTTOMRIGHT", scroller, "BOTTOMRIGHT", -4, PLOT_TOP + 3)
    referenceLabel = chartPane:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    referenceLabel:SetPoint("BOTTOMLEFT", scroller, "BOTTOMLEFT", 4, X_AXIS_H + REFERENCE_H + 6)
    referenceLabel:SetText("Recorded values")

    content = CreateFrame("Frame", nil, scroller)
    content:SetSize(GRAPH_WIDTH, view_h)
    scroller:SetScrollChild(content)

    -- Bottom control bar: zoom cluster on the right, range or scrollbar at left.
    chartRange = chartPane:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    chartRange:SetPoint("TOPLEFT", scroller, "BOTTOMLEFT", 0, -5)
    local controls_x = GRAPH_WIDTH - 82
    local function redraw() if current_draw then current_draw() end end
    local function ctl_button(text, x, w, onclick)
      local b = create_button(chartPane)
      b:SetPoint("TOPLEFT", scroller, "BOTTOMLEFT", x, -2)
      b:SetText(text)
      b:SetScript("OnClick", onclick)
      if not IS_FOREVER then setupButton(b) end
      b:SetSize(w, CONTROL_H - 4)
      return b
    end
    local function set_zoom(value)
      chartView.zoom = value
      if value == 0 then chartView.rightDay = nil end
      redraw()
    end
    local function set_mode(daily)
      if chartView.daily == daily then return end
      chartView.daily = daily
      redraw()
    end
    dailyButton = ctl_button("Daily", controls_x - 119, 52, function() set_mode(true) end)
    totalButton = ctl_button("Total", controls_x - 63, 52, function() set_mode(false) end)
    fitButton = ctl_button("Fit", controls_x, 34, function()
      set_zoom(0)
    end)
    ctl_button("-", controls_x + 37, 22, function()
      set_zoom(cur_col_width / 1.5)
    end)
    ctl_button("+", controls_x + 60, 22, function()
      set_zoom(math.min(MAX_ZOOM, cur_col_width * 1.5))
    end)

    slider = CreateFrame("Slider", nil, chartPane)
    slider:SetOrientation("HORIZONTAL")
    slider:SetPoint("TOPLEFT", scroller, "BOTTOMLEFT", 0, -2)
    slider:SetPoint("TOPRIGHT", scroller, "BOTTOMRIGHT", -207, -2)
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
      if not settingScroll then
        chartView.rightDay = chartStartDay + (value + GRAPH_WIDTH) / cur_col_width
      end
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
      local left = self:GetLeft()
      if not left then return end
      local mx = GetCursorPosition() / self:GetEffectiveScale() + self:GetHorizontalScroll()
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
  plotTitle:SetText(showDaily and "Daily change" or "Recorded values")
  referenceLabel:SetShown(showDaily)
  if showDaily then
    dailyButton:LockHighlight()
    totalButton:UnlockHighlight()
  else
    dailyButton:UnlockHighlight()
    totalButton:LockHighlight()
  end
  for i = 1, texUsed do texPool[i]:Hide() end
  for i = 1, fsUsed do fsPool[i]:Hide() end
  for _, label in ipairs(yLabels) do label:Hide() end
  texUsed, fsUsed = 0, 0
  if scroller._hoverIdx then GameTooltip:Hide() end
  scroller._hoverIdx = nil
  content.cols = {}       -- per-column tooltip text, filled during the draw
  content.colWidth = nil  -- pixel width of one day column, for x -> column math
  chartPane:Show()
  return content
end

-- Keep the rightmost visible date when switching views or sections.
local function apply_scroll(content_width)
  local range = math.max(0, content_width - GRAPH_WIDTH)
  if range < 0.01 then range = 0 end
  local target = range
  if chartView.rightDay then
    target = math.max(0, math.min(range, (chartView.rightDay - chartStartDay) * cur_col_width - GRAPH_WIDTH))
  end
  settingScroll = true
  slider:SetMinMaxValues(0, range)
  slider:SetValue(target)
  scroller:SetHorizontalScroll(target)
  settingScroll = false
  if range == 0 then fitButton:LockHighlight() else fitButton:UnlockHighlight() end
  if range > 0 then
    slider:Show()
    chartRange:Hide()
  else
    slider:Hide()
    chartRange:Show()
  end
end

local function format_duration(seconds)
  if seconds == nil then return "—" end
  local minutes = math.floor(seconds / 60)
  if minutes < 60 then return minutes.." min" end
  local hours = math.floor(minutes / 60)
  if minutes % 60 == 0 then return hours.." h" end
  return hours.." h "..(minutes % 60).." min"
end

-- Format a single data value for a tooltip line, matching the chart's units.
local function format_value(v, valType)
  if valType == "time" then
    return format_duration(v)
  elseif valType == "gold" then
    return string.format("%.2f", v / 10000):gsub("%.?0+$", "").." g"
  else
    return tostring(math.floor(v + 0.5))
  end
end

local function format_change(value, kind, showPlus)
  local amount = math.abs(value)
  local text
  if kind == "time" and amount > 0 and amount < 60 then
    text = amount.." s"
  elseif kind == "gold" then
    text = string.format("%.4f", amount / 10000):gsub("%.?0+$", "").." g"
  else
    text = format_value(amount, kind)
  end
  local sign = value < 0 and "-" or (showPlus and value > 0 and "+" or "")
  return sign..text
end

local function setup_navigation(btn, label, draw, y)
  btn:SetPoint("TOPLEFT", sidebar, "TOPLEFT", SIDEBAR_INSET, y)
  btn:SetText(label)
  btn:SetScript("OnClick", draw)
  if IS_FOREVER then
    btn:SetSize(132, 24)
  else
    setupButton(btn)
    btn:SetWidth(GRAPH_LEFT - 24)
    btn:GetHighlightTexture():SetBlendMode("ADD")
  end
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

local requesting
local foreverPlayedDeadline
if IS_FOREVER then
  -- Every chat frame can display the same response. Keep the marker until
  -- dispatch of TIME_PLAYED_MSG has finished, regardless of handler order.
  local display = ChatFrameUtil and ChatFrameUtil.DisplayTimePlayed
  if display then
    ChatFrameUtil.DisplayTimePlayed = function(...)
      if foreverPlayedDeadline and GetTime() < foreverPlayedDeadline then return end
      return display(...)
    end
  end
else
  local display = ChatFrame_DisplayTimePlayed
  ChatFrame_DisplayTimePlayed = function(...)
    if requesting then
      requesting = false
      return
    end
    if display then return display(...) end
  end
end

-- Ask the server for /played. This used to run every 3s inside the main ticker,
-- which spams the chat on modern clients (MoP+) where the message is printed
-- through a path the hook above no longer intercepts. "Time played" is a slowly
-- changing lifetime counter, so we only request it on login, on logout, and on a
-- slow timer -- enough to keep the time-played chart accurate.
function request_time_played()
  if IS_FOREVER then
    if not PLAYER or not IsLoggedIn() then return end
    local now = GetTime()
    if foreverPlayedDeadline and now < foreverPlayedDeadline then return end
    foreverPlayedDeadline = now + 10
  else
    requesting = true
  end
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
  -- Forever puts First Aid in a different slot; use the IDs, not slot names.
  for _, prof_id in pairs({GetProfessions()}) do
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
    local name = canonical_prof(secondary[i][1])
    if SECONDARY_PROF[name] then  -- skip Riding, class skills, etc.
      save_prof(name, secondary[i][2])
    end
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
  if not PLAYER then return end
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
  if curDate then curDate.text:SetText(get_date().."\n"..get_time()) end
  if footerDate and frame:IsShown() then refresh_footer_date() end
  if frame:IsShown() and summary:IsShown() and current_draw then current_draw() end
end)

-- Refresh the lifetime "time played" value occasionally during long sessions.
C_Timer.NewTicker(60, request_time_played)

function frame:TIME_PLAYED_MSG(timePlayed, timePlayedAtLevel)
  if foreverPlayedDeadline then
    local deadline = foreverPlayedDeadline
    C_Timer.After(0, function()
      if foreverPlayedDeadline == deadline then foreverPlayedDeadline = nil end
    end)
  end
  if not PLAYER then return end
  local player_level = UnitLevel("player")
  local t = today_data()
  t["time_played"] = timePlayed
  t["time_played_at_level"] = timePlayedAtLevel
  t["level"] = player_level
  if frame:IsShown() and current_draw == draw_time_played and summary:IsShown() then
    draw_time_played()
  end
end

-- Capture time played on login and on logout/zone changes so the chart stays
-- accurate without polling every few seconds.
function frame:PLAYER_ENTERING_WORLD()
  request_time_played()
end

function frame:PLAYER_LEAVING_WORLD()
  if not IS_FOREVER then request_time_played() end
end

function frame:UNIT_PORTRAIT_UPDATE()
  if refresh_character and self:IsShown() then refresh_character() end
end

function frame:PLAYER_LEVEL_UP(level)
  if refresh_character and self:IsShown() then refresh_character(level) end
end

function frame:ADDON_LOADED(addon)
  -- ADDON_LOADED fires once per loaded addon; only initialise for ours, and
  -- only once (otherwise the buttons created below stack up as duplicates).
  if addon ~= addonName then return end
  frame:UnregisterEvent("ADDON_LOADED")
  if IS_FOREVER and not IsLoggedIn() then
    frame:RegisterEvent("PLAYER_LOGIN")
    return
  end
  self:InitializeCharacter()
end

function frame:PLAYER_LOGIN()
  self:UnregisterEvent("PLAYER_LOGIN")
  self:InitializeCharacter()
end

function frame:InitializeCharacter()
  -- The Forever TOC makes this database character-local. Keep the existing
  -- layout inside it without depending on the realm API or the character name.
  REALM = IS_FOREVER and "Forever" or GetRealmName()
  PLAYER = IS_FOREVER and "Character" or UnitName("player")
  init_db()
  init_today_hks()
  if not CHRONICLE_DB[REALM][PLAYER]['start_ts'] then
    CHRONICLE_DB[REALM][PLAYER]['start_ts'] = time()
  end
  local btn_vpos = IS_FOREVER and -12 or -40
  local btn_vpos_offset = 28
  local function add_nav(btn, label, draw)
    setup_navigation(btn, label, draw, btn_vpos)
    navByDraw[draw] = btn
    btn_vpos = btn_vpos - btn_vpos_offset
  end
  add_nav(buttonTP, "Time played", draw_time_played)
  add_nav(buttonLevels, "Levels", draw_levels)
  add_nav(buttonQ, "Quests", draw_quests_done)
  add_nav(buttonGold, "Gold", draw_gold)
  add_nav(buttonHKs, "Honorable kills", draw_hks)

  if CAPS.achievements then
    local buttonAchievs = create_button(sidebar)
    add_nav(buttonAchievs, "Achievements", draw_achievs)
  end

  if not IS_FOREVER then
    local closeButton = CreateFrame("Button", nil, frameTitle, "UIPanelCloseButton")
    closeButton:ClearAllPoints()
    closeButton:SetPoint("RIGHT", frameTitle, "RIGHT", -4, 0)
    closeButton:SetSize(24, 24)
    closeButton:SetScript("OnClick", function() frame:Hide() end)
  end

  -- A button per real profession recorded for this character: primary ones
  -- first, then a gap, then the secondary ones. Non-professions (Riding, class
  -- skills, ...) are filtered out via IS_PROFESSION.
  local profs = CHRONICLE_DB[REALM][PLAYER]['profs']
  if profs then
    local primary, secondary = {}, {}
    for prof_name in pairs(profs) do
      if IS_PROFESSION[prof_name] then
        table.insert(SECONDARY_PROF[prof_name] and secondary or primary, prof_name)
      end
    end
    table.sort(primary)
    table.sort(secondary)
    local function add_prof_buttons(list)
      for _, prof_name in ipairs(list) do
        local b = create_button(sidebar)
        setup_navigation(b, prof_name, function() draw_prof(prof_name, b) end, btn_vpos)
        btn_vpos = btn_vpos - btn_vpos_offset
      end
    end
    add_prof_buttons(primary)
    if #primary > 0 and #secondary > 0 then
      btn_vpos = btn_vpos - btn_vpos_offset  -- gap between primary and secondary
    end
    add_prof_buttons(secondary)
  end
  sidebar_height = -btn_vpos + (IS_FOREVER and PANEL_TOP + PORTRAIT_FOOTER_HEIGHT + PANEL_BOTTOM or 40)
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

local function day_noon(ts)
  local d = date("*t", ts)
  return time({ year = d.year, month = d.month, day = d.day, hour = 12 })
end

local function plot_series(read)
  local start = day_noon(CHRONICLE_DB[REALM][PLAYER].start_ts)
  local today = day_noon(time())
  local count = math.max(1, math.floor((today - start) / 86400 + 0.5) + 1)
  local values, first, last, latest, maxValue, records = {}, nil, nil, nil, 0, 0
  for i = 1, count do
    local ts = start + (i - 1) * 86400
    local y, m, d = ymd(ts)
    local value = read(y, m, d)
    if value ~= nil then
      first = first or i
      last, latest = i, value
      records = records + 1
      maxValue = math.max(maxValue, value)
    end
    values[i] = { ts = ts, value = value, played = day_value(y, m, d, "today_played") ~= nil }
  end
  return values, first, last, latest, maxValue, records
end

local function scale_step(maxValue, kind, showDaily)
  local unit = kind == "gold" and not showDaily and 10000 or 1
  if kind == "time" then
    for _, step in ipairs({1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 14400}) do
      if (showDaily or step >= 60) and maxValue <= 5 * step then return step end
    end
    unit = 3600
  end
  local wanted = math.max(1, maxValue / (5 * unit))
  local power = 10 ^ math.floor(math.log(wanted) / math.log(10))
  for _, factor in ipairs({1, 2, 5, 10}) do
    if power * factor >= wanted then return power * factor * unit end
  end
  return power * 10 * unit
end

local function daily_changes(values, first, last)
  local changes = {}
  local previous = values[first].value
  local minimum, maximum = 0, 0
  -- The first snapshot is the baseline. Apply the same carry-forward as Total
  -- and compare adjacent points without writing to the saved history.
  for i = first + 1, last do
    local total = values[i].value or previous
    local change = total - previous
    changes[i] = change
    minimum, maximum = math.min(minimum, change), math.max(maximum, change)
    previous = total
  end
  return changes, minimum, maximum
end

local function draw_bar(x, right, base, height, active)
  local bar = chart_texture()
  bar:SetDrawLayer("ARTWORK")
  bar:SetColorTexture(0.81, 0.58, 0.28, active and 0.86 or 0.33)
  bar:SetPoint("BOTTOMLEFT", content, "BOTTOMLEFT", x, base)
  bar:SetPoint("BOTTOMRIGHT", content, "BOTTOMLEFT", right, base)
  bar:SetHeight(height)
end

local function draw_reference_segment(x, right, y, previousY)
  local line = chart_texture()
  line:SetDrawLayer("ARTWORK")
  line:SetColorTexture(0.86, 0.72, 0.51, 0.78)
  line:SetPoint("BOTTOMLEFT", content, "BOTTOMLEFT", x, y)
  line:SetPoint("BOTTOMRIGHT", content, "BOTTOMLEFT", right, y)
  line:SetHeight(1.5)
  if previousY and previousY ~= y then
    local rise = chart_texture()
    rise:SetDrawLayer("ARTWORK")
    rise:SetColorTexture(0.86, 0.72, 0.51, 0.78)
    rise:SetPoint("BOTTOMLEFT", content, x, math.min(y, previousY))
    rise:SetSize(math.min(1.5, right - x), math.abs(y - previousY))
  end
end

local function plot_chart(values, first, last, maxValue, kind, valueLabel)
  local days = last - first + 1
  local showDaily = chartView.daily
  local changes, minimum, maximum = daily_changes(values, first, last)
  local step = scale_step(showDaily and math.max(math.abs(minimum), maximum) or maxValue, kind, showDaily)
  local minTick = showDaily and math.floor(minimum / step) or 0
  local maxTick = math.max(minTick + 2, math.ceil((showDaily and maximum or maxValue) / step))
  local base = showDaily and DAILY_BASE or X_AXIS_H
  local perUnit = (PLOT_TOP - base) / (step * (maxTick - minTick))
  local zero = base - minTick * step * perUnit
  local col_width = chart_col_width(days)
  local barInset = math.max(0, (col_width - MAX_BAR_WIDTH) / 2)
  local content_width = math.max(days * col_width, GRAPH_WIDTH)
  chartStartDay = math.floor(values[first].ts / 86400)
  prepare_content(showDaily)
  rangeLabel:SetText(("%d of %d days"):format(math.floor(GRAPH_WIDTH / col_width + 0.5), days))
  chartRange:SetText(date("%d %b", values[first].ts).." – "..date("%d %b", values[last].ts))
  content:SetWidth(content_width)
  content.colWidth = col_width
  draw_grid_lines(values, first, days, col_width, content_width, step, minTick, maxTick, kind, base, showDaily)
  local latest, previousY
  for i = first, last do
    local entry = values[i]
    local x = (i - first) * col_width
    local right = (i - first + 1) * col_width
    if entry.value ~= nil then latest = entry.value end
    local value = latest
    if showDaily then
      value = changes[i]
      local y = X_AXIS_H + latest / math.max(1, maxValue) * REFERENCE_H
      draw_reference_segment(x, right, y, previousY)
      previousY = y
    end
    if value and value ~= 0 then
      draw_bar(x + barInset, right - barInset, zero + math.min(0, value) * perUnit,
        math.abs(value) * perUnit, showDaily or entry.played)
    end
    local change = changes[i]
    local daily = change ~= nil and ("\nDaily change: "..format_change(change, kind, true)) or ""
    local suffix = entry.value == nil and " (last recorded)" or ""
    content.cols[i - first + 1] = date("%d %b %Y", entry.ts)..daily.."\n"..valueLabel..": "..format_value(latest, kind)..suffix
  end
  apply_scroll(content_width)
end

local function draw_chart(title, label, kind, read, draw, button)
  select_section(title, draw, button)
  local values, first, last, latest, maximum, records = plot_series(read)
  if records < 2 then
    local note = records == 1
      and "First day recorded\nThe chart appears once there are two days to compare."
      or "Waiting for the first recorded value."
    local playedToday = kind == "time" and format_duration(today_data().today_played) or nil
    show_summary(label, latest and format_value(latest, kind) or "—",
      playedToday and "Played today", playedToday, note)
    return
  end
  chartTitle.text:SetText(label..": "..format_value(latest, kind))
  plot_chart(values, first, last, maximum, kind, label)
end

local function render_stat(title, label, field, kind, draw)
  current_draw = draw
  draw_chart(title, label, kind, function(y, m, d)
    return day_value(y, m, d, field)
  end, draw)
end

function draw_time_played()
  render_stat("Time played", "Total played", "time_played", "time", draw_time_played)
end

function draw_levels()
  render_stat("Levels", "Level", "level", "level", draw_levels)
end

function draw_quests_done()
  render_stat("Quests", "Quests completed", "q_done", "quests", draw_quests_done)
end

function draw_gold()
  render_stat("Gold", "Gold", "money", "gold", draw_gold)
end

function draw_achievs()
  render_stat("Achievements", "Achievement points", "achievs", "achievs", draw_achievs)
end

function draw_hks()
  render_stat("Honorable kills", "Honorable kills", "hk_total", "hk_total", draw_hks)
end

function draw_prof(prof_name, button)
  current_draw = function() draw_prof(prof_name, button) end
  local lastRank
  draw_chart(prof_name, "Skill", "prof", function(y, m, d)
    local skills = prof_day_data(prof_name, y, m, d)
    local highest
    if skills then
      for rank in pairs(skills) do
        highest = math.max(highest or 0, rank)
      end
    end
    if highest then lastRank = highest end
    if highest or day_value(y, m, d, "today_played") ~= nil then return lastRank end
  end, nil, button)
end

function draw_grid_lines(values, first, days, col_width, content_width, step, minTick, maxTick, kind, base, showDaily)
  for i = minTick, maxTick do
    local y = base + (i - minTick) * (PLOT_TOP - base) / (maxTick - minTick)
    local line = chart_texture()
    line:SetDrawLayer("BACKGROUND")
    line:SetColorTexture(0.36, 0.29, 0.21, i == 0 and 0.9 or 0.46)
    line:SetSize(content_width, 1)
    line:SetPoint("BOTTOMLEFT", content, 0, y)

    local labelIndex = i - minTick + 1
    local label = yLabels[labelIndex]
    if not label then
      label = chartPane:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
      label:SetTextColor(0.74, 0.67, 0.56)
      yLabels[labelIndex] = label
    end
    label:ClearAllPoints()
    label:SetPoint("RIGHT", scroller, "BOTTOMLEFT", -8, y)
    local value = i * step
    label:SetText(kind == "time" and value == 0 and "0 h"
      or (showDaily and format_change(value, kind, false) or format_value(value, kind)))
    label:Show()
  end

  local date_step = math.max(1, math.ceil(88 / col_width))
  local previousX
  for i = 0, days - 1 do
    local x = (i + 0.5) * col_width
    local labelX = math.max(34, math.min(content_width - 34, x))
    if (i % date_step == 0 or i == days - 1)
        and (not previousX or labelX - previousX >= 70) then
      previousX = labelX
      local line = chart_texture()
      line:SetDrawLayer("BACKGROUND")
      line:SetColorTexture(0.36, 0.29, 0.21, 0.27)
      line:SetSize(1, PLOT_TOP - X_AXIS_H)
      line:SetPoint("BOTTOMLEFT", content, x, X_AXIS_H)
      local label = chart_fontstring()
      label:SetFont("Fonts\\ARIALN.ttf", 12)
      label:SetTextColor(0.74, 0.67, 0.56)
      label:SetPoint("BOTTOM", content, "BOTTOMLEFT", labelX, 7)
      label:SetText(date("%d %b", values[first + i].ts))
    end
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
