-- Minimap button: draggable launcher orbiting the Minimap edge, with an open
-- driver count badge and a soft pulse while the player has a ride to act on.
-- Left-click toggles the main window, right-click opens Settings.
local _, OS = ...

local UITheme = OS.UITheme
local safeNum, setBorderColor, ownedTip = UITheme.SafeNum, UITheme.SetBorderColor, UITheme.OwnedTip

-- Public module table. Keys: alertActive, pulseElapsed, button,
-- ApplyVisibility, SetShown, Toggle, Refresh, Create.
local M = { alertActive = false, pulseElapsed = 0 }
OS.MinimapButton = M

-- ==== Placement ====

-- Orbit radius just outside the Minimap edge; falls back to 80 when the
-- Minimap reports a non-positive width (hidden or not yet laid out).
local function minimapRadius()
  local width = safeNum(Minimap, "GetWidth") or 140
  return width > 0 and (width / 2 + 10) or 80
end

-- Anchors the button on the Minimap ring at the saved angle (degrees).
-- skipEnsure is set by the drag handler, which already ran EnsureDB.
local function positionButton(btn, radius, skipEnsure)
  if not btn or not Minimap then return end
  if not skipEnsure then OS.EnsureDB() end
  local r, angle = radius or minimapRadius(), math.rad(OS.Num(OS.db.ui.minimapAngle, 220))
  btn:ClearAllPoints()
  btn:SetPoint("CENTER", Minimap, "CENTER", math.cos(angle) * r, math.sin(angle) * r)
end

-- ==== Driver Counts ====

-- Open-driver count, cached against the AdapterHost drivers version and the
-- player faction so hover and refresh do not rescan the roster each time.
-- A nil version (host without GetDriversVersion) never hits the cache.
local countOpenDriversCached
do
  local cachedVersion, cachedFaction, cachedCount = nil, nil, 0

  function countOpenDriversCached()
    local host = OS.AdapterHost
    if not host or not host.CountOpenDrivers then return 0 end
    local getVersion = type(host.GetDriversVersion) == "function" and host.GetDriversVersion or nil
    local version = getVersion and getVersion() or nil
    local faction = type(OS.PlayerFaction) == "function" and OS.PlayerFaction() or ""
    if version ~= nil and cachedVersion == version and cachedFaction == faction then
      return cachedCount
    end
    local count = host.CountOpenDrivers()
    -- Re-read the version after counting so a bump during the scan is not
    -- cached against a stale count.
    cachedVersion, cachedFaction, cachedCount = (getVersion and getVersion() or version), faction, count
    return count
  end
end

-- Returns badgeNum, openDrivers, queueLen, drivingOpen, alert.
-- While driving with a queue the badge shows the queue length instead of open
-- drivers, so the driver count is only computed when forceCount asks for it.
-- skipCount returns just the queue/alert state (used while the button is hidden).
local function getCounts(forceCount, skipCount)
  local drivingOpen = not not (OS.Driver and OS.Driver.state ~= "closed")
  local queueLen = (OS.Driver and type(OS.Driver.queue) == "table") and #OS.Driver.queue or 0
  local riderPending = not not (OS.Rider and (OS.Rider.pendingInviteFrom ~= nil or OS.Rider.pendingSummon == true))
  local alert = (drivingOpen and queueLen > 0) or riderPending
  if skipCount then return 0, 0, queueLen, drivingOpen, alert end
  local openDrivers = (forceCount or not (drivingOpen and queueLen > 0)) and countOpenDriversCached() or 0
  return (drivingOpen and queueLen > 0) and queueLen or openDrivers, openDrivers, queueLen, drivingOpen, alert
end

-- ==== Alert Pulse ====

-- Tints the logo and badge border. elapsed drives a sine wave; a nil elapsed
-- paints the border even while the badge is hidden so it is correct on show.
local function applyPulseVisual(btn, active, elapsed)
  if not btn then return end
  if not active then
    if btn._osLogoTex and btn._osLogoTex.SetVertexColor then btn._osLogoTex:SetVertexColor(1, 1, 1, 1) end
    setBorderColor(btn.badge, .95, .78, .22)
    return
  end
  local wave = elapsed and (.5 + .5 * math.sin(elapsed * 4)) or 1
  local tint = .85 + .15 * wave
  if btn._osLogoTex and btn._osLogoTex.SetVertexColor then btn._osLogoTex:SetVertexColor(tint, tint * .96, 1, 1) end
  if elapsed == nil or btn._badgeShown then
    setBorderColor(btn.badge, .95 + .05 * wave, .78 + .17 * wave, .22 + .33 * wave)
  end
end

-- Starts or stops the pulse. The OnUpdate script is attached only while the
-- pulse runs and is throttled to 20 Hz to keep idle frame cost at zero.
local function setAlert(btn, active)
  local wasActive = M.alertActive
  active = not not active
  M.alertActive = active
  if not btn then return end
  if not active or not btn:IsShown() then
    if btn._pulseRunning then
      btn._pulseRunning, M.pulseElapsed = false, 0
      if btn.pulseDriver then btn.pulseDriver:SetScript("OnUpdate", nil) end
      applyPulseVisual(btn, false, nil)
    elseif wasActive or btn._pulseInit ~= true then
      btn._pulseInit = true
      applyPulseVisual(btn, false, nil)
    end
    return
  end
  if btn._pulseRunning then return end
  btn._pulseRunning, btn._pulseInit = true, true
  applyPulseVisual(btn, true, 1)
  if btn.pulseDriver then
    -- Build the step closure once per button and reuse it on every restart.
    if not btn._pulseStep then
      local acc = 0
      btn._pulseStep = function(_, dt)
        acc = acc + (dt or 0)
        if acc < .05 then return end
        M.pulseElapsed, acc = M.pulseElapsed + acc, 0
        if not M.alertActive or not btn:IsShown() then
          setAlert(btn, M.alertActive)
          return
        end
        applyPulseVisual(btn, true, M.pulseElapsed)
      end
    end
    btn.pulseDriver:SetScript("OnUpdate", btn._pulseStep)
  end
end

-- ==== Public API ====

function M.ApplyVisibility()
  OS.EnsureDB()
  local show = OS.db.ui.showMinimap ~= false
  if not M.button then return show end
  if show then
    M.button:Show()
    M.Refresh()
  else
    M.button:Hide()
    setAlert(M.button, M.alertActive)
  end
  return show
end

function M.SetShown(shown)
  OS.EnsureDB()
  OS.db.ui.showMinimap = not not shown
  return M.ApplyVisibility()
end

function M.Toggle()
  OS.EnsureDB()
  return M.SetShown(OS.db.ui.showMinimap == false)
end

-- Updates the badge text/colour and the pulse. Each widget call is guarded by
-- a last-value field so repeated refreshes with unchanged state touch nothing.
function M.Refresh()
  local btn = M.button
  if not btn then return end
  if btn.IsShown and not btn:IsShown() then
    setAlert(btn, select(5, getCounts(false, true)))
    return
  end
  local badgeNum, _, queueLen, drivingOpen, alert = getCounts()
  if btn.badge and btn.badgeText then
    if badgeNum > 0 then
      if btn._lastBadgeNum ~= badgeNum then
        btn._lastBadgeNum = badgeNum
        local text = badgeNum > 99 and "99+" or tostring(badgeNum)
        if btn._lastBadgeText ~= text then
          btn.badgeText:SetText(text)
          btn._lastBadgeText = text
        end
      end
      -- Red pill while the badge counts our own ride queue, dark otherwise.
      local driveQueue = not not (drivingOpen and queueLen > 0)
      if btn._lastBadgeDriveQ ~= driveQueue and btn.badge.SetBackdropColor then
        btn._lastBadgeDriveQ = driveQueue
        btn.badge:SetBackdropColor(driveQueue and .45 or .08, driveQueue and .1 or .07, driveQueue and .08 or .05, 1)
      end
      if not btn._badgeShown then
        btn.badge:Show()
        btn._badgeShown = true
      end
    else
      btn._lastBadgeNum = 0
      if btn._lastBadgeText ~= "" then
        btn.badgeText:SetText("")
        btn._lastBadgeText = ""
      end
      if btn._badgeShown ~= false then
        btn.badge:Hide()
        btn._badgeShown = false
      end
    end
  end
  setAlert(btn, alert)
end

-- ==== Frame Construction ====

local function addTexture(parent, layer, sublevel, path, width, height, point)
  local tex = parent:CreateTexture(nil, layer, nil, sublevel)
  tex:SetTexture(path)
  tex:SetSize(width, height)
  tex:SetPoint(point, parent, point, 0, 0)
  return tex
end

-- Builds the button once (PLAYER_LOGIN); later calls return the same frame.
function M.Create()
  local createFrame = CreateFrame
  if M.button or type(createFrame) ~= "function" then return M.button end
  local parent = Minimap or UIParent
  if not parent then return nil end

  local btn = createFrame("Button", "OpenSummonMinimapButton", parent)
  local wow = UITheme.WOW
  -- FULLSCREEN strata + clamping keeps the icon above Minimap overlays and on screen.
  btn:SetSize(32, 32)
  btn:SetFrameStrata("FULLSCREEN")
  btn:SetMovable(true)
  if btn.SetClampedToScreen then btn:SetClampedToScreen(true) end
  btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  btn:RegisterForDrag("LeftButton")

  -- Stock-style minimap chrome: dark disc, tracking ring, additive hover glow.
  addTexture(btn, "BACKGROUND", -1, wow.mmBg, 22, 22, "CENTER")
  btn._osMmRing = addTexture(btn, "OVERLAY", 1, wow.mmRing, 53, 53, "TOPLEFT")
  local highlight = addTexture(btn, "OVERLAY", 2, wow.mmHl, 32, 32, "CENTER")
  if highlight.SetBlendMode then highlight:SetBlendMode("ADD") end
  highlight:Hide()
  btn._osMmHl = highlight

  -- Count badge: the pill backdrop is painted once here; Refresh only recolours it.
  local badge = createFrame("Frame", nil, btn, "BackdropTemplate")
  badge:SetSize(18, 14)
  badge:SetPoint("BOTTOMRIGHT", btn, "BOTTOMRIGHT", 3, -2)
  UITheme.PaintBackdrop(badge, { .08, .07, .05, 1 }, { .95, .78, .22, 1 }, "pill")
  local badgeText = badge:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  badgeText:SetPoint("CENTER", 0, 0)
  badgeText:SetText("")
  badge:Hide()
  btn.badge, btn.badgeText, btn.pulseDriver = badge, badgeText, createFrame("Frame", nil, btn)
  UITheme.ApplyMinimapLogo(btn)

  btn:SetScript("OnClick", function(_, mouseButton)
    local mainWindow = OS.MainWindow
    if not mainWindow then return end
    if mouseButton == "RightButton" then
      if mainWindow.ShowTab then mainWindow.ShowTab("settings") end
    elseif mainWindow.Toggle then
      mainWindow.Toggle()
    end
  end)

  -- Drag: follow the cursor around the Minimap centre, snapping to half
  -- degrees. Last cursor position and angle skip work when nothing moved.
  local lastX, lastY, dragRadius, lastAngle

  local function onDragUpdate(self)
    local minimap = Minimap
    if not minimap or type(GetCursorPosition) ~= "function" then return end
    local ok, cursorX, cursorY = pcall(GetCursorPosition)
    if not ok then return end
    cursorX, cursorY = OS.OptNum(cursorX), OS.OptNum(cursorY)
    if not cursorX or not cursorY or (cursorX == lastX and cursorY == lastY) then return end
    lastX, lastY = cursorX, cursorY
    if type(minimap.GetCenter) ~= "function" then return end
    local centerOk, centerX, centerY = pcall(minimap.GetCenter, minimap)
    centerX, centerY = centerOk and OS.OptNum(centerX) or nil, centerOk and OS.OptNum(centerY) or nil
    -- Cursor coordinates are in screen pixels; Minimap centre is in its own scale.
    local scale = safeNum(minimap, "GetEffectiveScale") or 1
    if scale <= 0 then scale = 1 end
    if centerX and centerY then
      local angle = math.floor(math.deg(math.atan2((cursorY / scale) - centerY, (cursorX / scale) - centerX)) * 2 + .5) * .5
      if angle == lastAngle then return end
      lastAngle = angle
      OS.EnsureDB()
      OS.db.ui.minimapAngle = angle
      positionButton(self, dragRadius, true)
    end
  end

  local function stopDrag(self)
    self:SetScript("OnUpdate", nil)
    lastX, lastY, dragRadius, lastAngle = nil
  end

  btn:SetScript("OnDragStart", function(self)
    dragRadius, lastX, lastY, lastAngle = minimapRadius()
    self:SetScript("OnUpdate", onDragUpdate)
  end)
  btn:SetScript("OnDragStop", stopDrag)
  btn:SetScript("OnHide", function(self)
    stopDrag(self)
    if self._osMmHl then self._osMmHl:Hide() end
    ownedTip(self)
    setAlert(self, M.alertActive)
  end)
  btn:SetScript("OnShow", function(self)
    if M.alertActive then setAlert(self, true) end
  end)

  btn:SetScript("OnEnter", function(self)
    if self._osMmHl then self._osMmHl:Show() end
    local tip = GameTooltip
    if not tip then return end
    local _, openDrivers, queueLen, drivingOpen = getCounts(true)
    tip:SetOwner(self, "ANCHOR_LEFT")
    tip:AddLine("OpenSummons v" .. OS.VERSION, 1, .82, 0)
    if drivingOpen then
      tip:AddLine("Driving: " .. OS.Str(OS.Driver.state, "open") .. " (Queue: " .. queueLen .. ")", .96, .9, .78)
    end
    tip:AddLine("Open drivers: " .. openDrivers, 1, 1, 1)
    tip:AddLine("Left-click: Toggle window", .85, .8, .7)
    tip:AddLine("Right-click: Settings", .85, .8, .7)
    tip:AddLine("Drag: Move icon", .85, .8, .7)
    tip:Show()
  end)
  btn:SetScript("OnLeave", function(self)
    if self._osMmHl then self._osMmHl:Hide() end
    if GameTooltip then GameTooltip:Hide() end
  end)

  positionButton(btn)
  M.button = btn
  M.ApplyVisibility()
  return btn
end

-- ==== Event Wiring ====

-- DRIVERS_CHANGED can fire in bursts while sightings stream in, so badge
-- refreshes are coalesced (0.2 s while driving, 1 s otherwise). When the badge
-- shows our own queue the driver count is not displayed, so nothing is queued.
do
  local refreshQueued = false

  local function flushRefresh()
    refreshQueued = false
    M.Refresh()
  end

  local function queueDriversRefresh()
    if refreshQueued then return end
    if not M.button or (M.button.IsShown and not M.button:IsShown()) then return end
    local driving = OS.Driver and OS.Driver.state ~= "closed"
    if driving and type(OS.Driver.queue) == "table" and #OS.Driver.queue > 0 then return end
    refreshQueued = true
    OS.After(driving and .2 or 1, flushRefresh)
  end

  OS.On("DRIVERS_CHANGED", queueDriversRefresh)
end
OS.On("DRIVER_CHANGED", M.Refresh)
OS.On("RIDER_CHANGED", M.Refresh)
OS.On("DB_READY", M.ApplyVisibility)
OS.RegisterEvent("PLAYER_LOGIN", M.Create)
