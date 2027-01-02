local _, OS = ...

-- ==== Module Header & Label Presets ====

local UITheme = OS.UITheme
-- Captured once at file load, matching the frozen v0.5.2 behavior.
local setVertex, isVis = UITheme.SetVertex, UITheme.IsVis

local StepBar = {}
OS.StepBar = StepBar

-- Five-step label presets shown under each node (non-compact bars only).
StepBar.RIDER_LABELS = { "Requested", "Join", "Accept", "Pay", "Done" }
StepBar.DRIVER_LABELS = { "Request", "Join", "Summon", "Pay", "Finish" }
StepBar.MAGE_RIDER_LABELS = { "Requested", "Join", "Scroll", "Pay", "Done" }
StepBar.MAGE_DRIVER_LABELS = { "Request", "Join", "Scroll", "Pay", "Finish" }

-- Thin tooltip border drawn around the track; applied once per bar in Create.
local TRACK_BACKDROP = {
  edgeFile = UITheme.WOW.tipBd,
  edgeSize = 8,
  insets = { left = 2, right = 2, top = 2, bottom = 2 },
}

-- Only "purple" and "green" exist; every other accent (including "gold" and
-- "blue") falls back to "purple" in resolveAccent.
local ACCENTS = {
  purple = {
    tint = { 0.26, 0.58, 0.94, 1 },
    glow = { 0.26, 0.58, 0.94, 0.45 },
    caption = { 1, 0.86, 0.35, 1 },
    act = { 0.18, 0.44, 0.84, 1 },
  },
  green = {
    tint = { 0.2, 0.85, 0.32, 1 },
    glow = { 0.2, 0.85, 0.32, 0.45 },
    caption = { 0.65, 0.95, 0.7, 1 },
    act = { 0.16, 0.68, 0.28, 1 },
  },
}

-- Node palette. Prefixes: d = done, a = active, m = upcoming (muted).
-- Suffixes: l = label, a = art, r = ring, n = number; w = white number text.
local NODE_COLORS = {
  w = { 1, 1, 1, 1 },
  dl = { 0.25, 0.88, 0.35, 1 },
  al = { 1, 0.82, 0, 1 },
  mn = { 0.76, 0.72, 0.62, 1 },
  ml = { 0.62, 0.58, 0.5, 0.9 },
  da = { 0.16, 0.58, 0.24, 1 },
  dr = { 0.75, 0.65, 0.38, 1 },
  ar = { 1, 0.86, 0.35, 1 },
  ma = { 0.18, 0.16, 0.14, 1 },
  mr = { 0.48, 0.44, 0.38, 0.9 },
}

-- ==== Step Resolution Helpers ====

-- Returns the accent key and its palette, defaulting to "purple".
local function resolveAccent(accent)
  if ACCENTS[accent] then
    return accent, ACCENTS[accent]
  end
  if type(accent) == "string" then
    local lowered = accent:lower()
    if ACCENTS[lowered] then
      return lowered, ACCENTS[lowered]
    end
  end
  return "purple", ACCENTS.purple
end

local function setTextColor(fontString, rgba)
  fontString:SetTextColor(rgba[1], rgba[2], rgba[3], rgba[4] or 1)
end

-- Maps a 0-based step onto a 0..1 fill ratio: step 1 sits at the track start
-- and the last step fills the whole track.
function StepBar.ComputeProgress(step, totalSteps)
  local total = math.floor(tonumber(totalSteps) or 5)
  local current = math.floor(tonumber(step) or 0)
  if total <= 1 then
    return current >= 1 and 1 or 0
  end
  if current <= 0 then
    return 0
  end
  local ratio = (current - 1) / (total - 1)
  return ratio > 1 and 1 or ratio
end

do
  local function hasValue(v)
    return v ~= nil and v ~= false and v ~= ""
  end

  -- Lowercases a stage string only when it contains uppercase letters.
  local function normalizeStage(stage)
    return type(stage) == "string" and (stage:find("%u") and stage:lower() or stage) or ""
  end

  -- Branch order matters: pending popups outrank the stage they precede
  -- (summon popup before "summon_accepted", group invite before "ingroup").
  function StepBar.RiderStep(ride, pendingInviteFrom, pendingSummon)
    if type(ride) ~= "table" then
      return 0, ""
    end
    local stage = normalizeStage(ride.stage)
    local price = math.floor(tonumber(ride.price) or 0)
    local isMage = ride.isMageScroll == true

    if stage == "done" then
      return 5, "Done - finish"
    elseif stage == "paid" then
      return 5, "Paid - thank & leave"
    elseif stage == "arrived" then
      return price <= 0 and 5 or 4,
        price <= 0 and (isMage and "Free MageSS ride - thank & leave" or "Free ride - thank & leave")
          or "Pay summoner via trade"
    elseif hasValue(pendingSummon) then
      return 3, "Accept summon popup"
    elseif stage == "summon_accepted" then
      return 3, isMage and "Scroll cast - teleporting" or "Teleporting to destination"
    elseif stage == "portal" then
      return 3, "Portal open - waiting clickers"
    elseif stage == "summoning" then
      return 3, "Warlock casting summon"
    elseif stage == "failed" then
      return 3, "Summon failed - waiting retry"
    elseif hasValue(pendingInviteFrom) then
      return 2, "Accept group invite"
    elseif stage == "ingroup" then
      return isMage and 3 or 2,
        isMage and "In group - use Scroll of Liminal Passage" or "In group - waiting for summon"
    elseif stage == "invited" then
      return 2, "Invite sent - join group"
    elseif stage == "accepted" then
      return 2, "Accepted - waiting invite"
    end
    return 1, "Summon requested"
  end

  function StepBar.DriverStep(entry, tradeState)
    if type(entry) ~= "table" then
      return 0, ""
    end
    local stage = normalizeStage(entry.stage)
    local price = math.floor(tonumber(entry.price) or 0)
    local isMage = entry.isMageScroll == true
    -- Only an open trade window bound to this exact request counts as trading.
    local trading = type(tradeState) == "table" and tradeState.open and tradeState.reqId ~= nil
      and entry.id ~= nil and tradeState.reqId == entry.id

    if stage == "paid" then
      return 5, "Paid - click Thank & Finish"
    elseif stage == "arrived" and price <= 0 then
      return 5, (isMage and "Free MageSS ride - click Finish")
        or ((entry.isQuickRide or entry.adapterId == "sumunion" or entry.adapterId == "wyft")
          and "Free ride - click Finish")
        or "Arrived - click Finish"
    elseif trading then
      return 4, "Trading - verify & confirm"
    elseif stage == "arrived" then
      return 4, "Waiting for trade & payment"
    elseif stage == "summon_accepted" then
      return 3, isMage and "Mage used scroll - teleporting" or "Rider accepted - teleporting"
    elseif stage == "portal" then
      return 3, "Portal up - waiting accept"
    elseif stage == "summoning" then
      return 3, "Casting - crew click portal"
    elseif stage == "joined" then
      return 3, isMage and "In group - waiting for MageSS scroll" or "In group - click Summon"
    elseif stage == "invited" then
      return 2, "Invited - waiting to join"
    elseif stage == "accepted" then
      return 2, "Accepted - click Invite"
    end
    return 1, "Request received"
  end
end

-- ==== Layout, Node Styling & Pulse Driver ====

-- Sizes the bar and positions the track, fill anchor and nodes. Resets the
-- cached fill width so the next fill update always repaints.
local function layoutBar(bar, width)
  width = type(width) == "number" and width > 0 and width or bar._width
  local height, stepCount, pillSize, compact = bar._height, bar._stepCount, bar._pillSize, bar._compact
  local trackHeight, fillHeight = compact and 12 or 18, compact and 7 or 10
  bar._width = width
  bar:SetSize(width, height)

  local halfPill = math.floor(pillSize / 2)
  local inset = compact and halfPill + 2 or math.max(halfPill + 6, math.min(34, math.floor(width / (stepCount * 2))))
  local span = math.max(1, width - 2 * inset)
  local y = compact and -math.floor(height / 2) or -(halfPill + 5)
  bar._trackSpan, bar._lastFillW = span, nil

  local trackMid = bar.trackMid
  trackMid:ClearAllPoints()
  trackMid:SetPoint("LEFT", bar, "TOPLEFT", inset, y)
  trackMid:SetSize(span, math.max(4, trackHeight - 4))
  if bar.classicTrackBg then
    bar.classicTrackBg:ClearAllPoints()
    bar.classicTrackBg:SetPoint("TOPLEFT", trackMid, "TOPLEFT", -2, 2)
    bar.classicTrackBg:SetPoint("BOTTOMRIGHT", trackMid, "BOTTOMRIGHT", 2, -2)
  end
  bar.trackFill:ClearAllPoints()
  bar.trackFill:SetPoint("LEFT", bar, "TOPLEFT", inset, y)
  bar.trackFill:SetHeight(fillHeight)

  local gap = stepCount > 1 and span / (stepCount - 1) or 0
  for index = 1, stepCount do
    local node = bar.nodes[index]
    if node then
      local size = node.state == "active" and pillSize + (compact and 4 or 6) or pillSize
      node:ClearAllPoints()
      node:SetPoint("CENTER", bar, "TOPLEFT", inset + gap * (index - 1), y)
      node:SetSize(size, size)
    end
  end
end

local function styleNode(node, pillSize, activeSize, state, palette)
  local size = state == "active" and activeSize or pillSize
  node:SetSize(size, size)
  if state == "done" then
    setVertex(node.art, NODE_COLORS.da)
    setVertex(node.ring, NODE_COLORS.dr)
    setTextColor(node.num, NODE_COLORS.w)
    if node.label then
      setTextColor(node.label, NODE_COLORS.dl)
    end
    node.glow:Hide()
  elseif state == "active" then
    setVertex(node.art, palette.act)
    setVertex(node.ring, NODE_COLORS.ar)
    setTextColor(node.num, NODE_COLORS.w)
    if node.label then
      setTextColor(node.label, NODE_COLORS.al)
    end
    setVertex(node.glow, palette.glow)
    node.glow:Show()
  else
    setVertex(node.art, NODE_COLORS.ma)
    setVertex(node.ring, NODE_COLORS.mr)
    setTextColor(node.num, NODE_COLORS.mn)
    if node.label then
      setTextColor(node.label, NODE_COLORS.ml)
    end
    node.glow:Hide()
  end
end

local function stopPulse(bar)
  if bar._pulseRunning then
    bar._pulseRunning, bar._pAcc = false, 0
    bar:SetScript("OnUpdate", nil)
  end
end

-- Throttled to one glow update per 0.05 s of accumulated time; frame deltas
-- outside (0, 0.25) are treated as a nominal 0.016 s frame. The glow alpha
-- stays strictly positive (0.32..0.72), so the node never needs hiding here.
local function onPulseUpdate(bar, elapsed)
  if not isVis(bar) then
    stopPulse(bar)
    return
  end
  local acc = (bar._pAcc or 0) + (type(elapsed) == "number" and elapsed > 0 and elapsed < 0.25 and elapsed or 0.016)
  if acc < 0.05 then
    bar._pAcc = acc
    return
  end
  bar._pulseT, bar._pAcc = bar._pulseT + acc, 0
  local node = bar.nodes[bar.currentStep]
  if node and node.glow then
    node.glow:SetAlpha(0.52 + math.sin(bar._pulseT * 3.6) * 0.2)
  end
end

-- Runs the pulse only while a step is active and the bar is visible. Seeding
-- _pAcc with 0.05 makes the first frame paint immediately.
local function syncPulse(bar)
  if bar.currentStep > 0 and isVis(bar) then
    if not bar._pulseRunning then
      bar._pulseRunning, bar._pAcc = true, 0.05
      bar:SetScript("OnUpdate", onPulseUpdate)
    end
  else
    stopPulse(bar)
  end
end

-- bar:Layout(width): re-lays out the bar and repaints the current fill.
local function layoutAndFill(bar, width)
  layoutBar(bar, width)
  if bar.progress > 0 then
    local fillWidth = math.max(1, bar._trackSpan * bar.progress)
    bar._lastFillW = fillWidth
    bar.trackFill:SetWidth(fillWidth)
    bar.trackFill:SetTexCoord(0, math.max(0.05, bar.progress), 0, 1)
  end
end

-- bar:SetState(step, labels, accent, caption). Every widget write is
-- dirty-checked against cached _last* fields so repeated calls stay cheap.
local function setState(bar, step, labels, accent, caption)
  local stepCount = bar._stepCount
  step = math.floor(tonumber(step) or 0)
  if step < 0 then
    step = 0
  elseif step > stepCount then
    step = stepCount
  end
  local accentKey, palette = resolveAccent(accent)
  local progress = StepBar.ComputeProgress(step, stepCount)
  bar.currentStep, bar.progress, bar.accent = step, progress, accentKey

  -- Track fill and tip
  if bar._lastFillAccent ~= accentKey then
    bar._lastFillAccent = accentKey
    setVertex(bar.trackFill, palette.tint)
    bar.trackTip:SetVertexColor(palette.tint[1], palette.tint[2], palette.tint[3], 0.9)
  end
  if progress > 0 then
    local fillWidth = math.max(1, bar._trackSpan * progress)
    if bar._lastFillW ~= fillWidth or bar._lastProgress ~= progress then
      bar._lastFillW, bar._lastProgress = fillWidth, progress
      bar.trackFill:SetWidth(fillWidth)
      bar.trackFill:SetTexCoord(0, math.max(0.05, progress), 0, 1)
    end
    if not bar._fillShown then
      bar._fillShown = true
      bar.trackFill:Show()
    end
    local showTip = progress < 1
    if bar._tipShown ~= showTip then
      bar._tipShown = showTip
      if showTip then
        bar.trackTip:Show()
      else
        bar.trackTip:Hide()
      end
    end
  else
    bar._lastProgress, bar._lastFillW = 0, 0
    if bar._fillShown ~= false then
      bar._fillShown = false
      bar.trackFill:Hide()
    end
    if bar._tipShown ~= false then
      bar._tipShown = false
      bar.trackTip:Hide()
    end
  end

  -- Nodes: labels, then done / active / upcoming styling
  local hasLabels = type(labels) == "table"
  local activeSize = bar._pillSize + (bar._compact and 4 or 6)
  for index = 1, stepCount do
    local node = bar.nodes[index]
    if node then
      if hasLabels and node.label then
        local text = labels[index] or ""
        if node._lastLabel ~= text then
          node._lastLabel = text
          node.label:SetText(text)
        end
      end
      local state = step > 0 and index < step and "done"
        or step > 0 and index == step and "active"
        or "upcoming"
      if node._lastState ~= state or (state == "active" and node._lastAccent ~= accentKey) then
        node._lastState, node._lastAccent, node.state = state, accentKey, state
        styleNode(node, bar._pillSize, activeSize, state, palette)
      end
    end
  end
  syncPulse(bar)

  -- Caption above the track
  local text = type(caption) == "string" and caption or ""
  bar.captionText = text
  if text ~= "" then
    if bar._lastCaption ~= text then
      bar._lastCaption = text
      bar.caption:SetText(text)
    end
    if bar._lastCapAccent ~= accentKey then
      bar._lastCapAccent = accentKey
      setTextColor(bar.caption, palette.caption)
    end
    if not bar._capShown then
      bar._capShown = true
      bar.caption:Show()
    end
  else
    if bar._lastCaption ~= "" then
      bar._lastCaption = ""
      bar.caption:SetText("")
    end
    if bar._capShown ~= false then
      bar._capShown = false
      bar.caption:Hide()
    end
  end
end

-- ==== StepBar Constructor ====

-- Returns nil when the frame API is unavailable (e.g. headless test loads).
function StepBar.Create(parent, width, stepCount, compact)
  local createFrame = CreateFrame
  if type(createFrame) ~= "function" then
    return nil
  end
  width = type(width) == "number" and width > 0 and width or 280
  stepCount = type(stepCount) == "number" and stepCount >= 2 and math.floor(stepCount) or 5
  compact = not not compact
  local height, pillSize, WOW = compact and 34 or 58, compact and 22 or 28, UITheme.WOW

  local bar = createFrame("Frame", nil, parent or UIParent)
  bar._width, bar._height, bar._stepCount, bar._compact, bar._pillSize = width, height, stepCount, compact, pillSize
  bar._pulseT, bar._pulseRunning, bar.currentStep, bar.progress = 0, false, 0, 0
  bar.accent, bar.captionText, bar.nodes = "purple", "", {}
  bar:EnableMouse(false)

  local baseLevel = bar.GetFrameLevel and bar:GetFrameLevel() or 1

  -- Track border frame: the backdrop is set exactly once here; later layout
  -- passes only move it.
  local trackBg = createFrame("Frame", nil, bar, "BackdropTemplate")
  if trackBg.EnableMouse then
    trackBg:EnableMouse(false)
  end
  if trackBg.SetFrameLevel and bar.GetFrameLevel then
    trackBg:SetFrameLevel(baseLevel + 1)
  end
  if trackBg.SetBackdrop then
    trackBg:SetBackdrop(TRACK_BACKDROP)
    trackBg:SetBackdropBorderColor(0.65, 0.56, 0.38, 0.95)
  end
  bar.classicTrackBg = trackBg

  local trackMid = bar:CreateTexture(nil, "BACKGROUND", nil, 1)
  trackMid:SetTexture(WOW.statusBar)
  setVertex(trackMid, { 0.16, 0.13, 0.09, 1 })
  bar.trackMid = trackMid

  local trackFill = bar:CreateTexture(nil, "ARTWORK", nil, 0)
  trackFill:SetTexture(WOW.statusBar)
  bar.trackFill = trackFill

  local trackTip = bar:CreateTexture(nil, "ARTWORK", nil, 2)
  trackTip:SetTexture("Interface\\Cooldown\\star4")
  trackTip:SetBlendMode("ADD")
  local tipSize = compact and 16 or 22
  trackTip:SetSize(tipSize, tipSize)
  trackTip:SetPoint("CENTER", trackFill, "RIGHT", 0, 0)
  bar.trackTip = trackTip

  local caption = bar:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  caption:SetPoint("BOTTOMLEFT", bar, "TOPLEFT", 0, 2)
  caption:SetPoint("BOTTOMRIGHT", bar, "TOPRIGHT", 0, 2)
  caption:SetJustifyH("LEFT")
  caption:SetWordWrap(false)
  bar.caption = caption

  local numFont = compact and "GameFontNormalSmall" or "GameFontNormal"
  for index = 1, stepCount do
    local node = createFrame("Frame", nil, bar)
    node:EnableMouse(false)
    node:SetFrameLevel(baseLevel + 2)

    local glow = node:CreateTexture(nil, "BACKGROUND", nil, -1)
    glow:SetPoint("CENTER", node, "CENTER", 0, 0)
    glow:SetSize(pillSize + 16, pillSize + 16)
    glow:SetTexture("Interface\\Cooldown\\star4")
    glow:SetBlendMode("ADD")
    node.glow = glow

    local art = node:CreateTexture(nil, "ARTWORK", nil, 0)
    art:SetTexture(WOW.mmBg)
    art:SetPoint("TOPLEFT", node, "TOPLEFT", 0, 0)
    art:SetPoint("BOTTOMRIGHT", node, "BOTTOMRIGHT", 0, 0)
    node.art = art

    local ring = node:CreateTexture(nil, "ARTWORK", nil, 2)
    ring:SetTexture(WOW.goldRing)
    ring:SetPoint("TOPLEFT", node, "TOPLEFT", -2, 2)
    ring:SetPoint("BOTTOMRIGHT", node, "BOTTOMRIGHT", 2, -2)
    node.ring = ring

    local num = node:CreateFontString(nil, "OVERLAY", numFont)
    num:SetPoint("CENTER", node, "CENTER", 0, 0)
    num:SetText(tostring(index))
    if num.SetShadowColor then
      num:SetShadowColor(0, 0, 0, 0.95)
    end
    if num.SetShadowOffset then
      num:SetShadowOffset(1, -1)
    end
    node.num = num

    -- Compact bars have no room for labels under the nodes.
    if not compact then
      local label = node:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      label:SetPoint("TOP", node, "BOTTOM", 0, -4)
      label:SetJustifyH("CENTER")
      label:SetWordWrap(false)
      label:SetText("")
      node.label = label
    end

    bar.nodes[index] = node
  end

  bar.Layout, bar.SetState = layoutAndFill, setState
  bar:HookScript("OnShow", syncPulse)
  bar:HookScript("OnHide", stopPulse)
  layoutBar(bar, width)
  return bar
end
