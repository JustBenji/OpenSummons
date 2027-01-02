-- UI/QuickBookMenu.lua
-- Quick Book Ride views: destination list, zoomable Azeroth (947) hub map with
-- cluster picker and status strip, and empty-state Ride Bounty request card.
-- Consumes shared widget builders from OS.MainWindow.Helpers and styles from OS.UITheme.

local _, OS = ...

-- ==== Module State, Constants & Cache Invalidation ====

local Theme = OS.UITheme

local QBM = {
  built = false,
  hovering = false,
  dirty = false,
  mapTiles = {},
  officialMapLoaded = false,
  officialMapAttempted = false,
  lastPrefillFilter = "",
  mapZoom = 1,
  panX = 0,
  panY = 0,
  clusterPopOpen = false,
  _lastTileZoom = 1,
}
OS.QuickBookMenu = QBM

local MAP_W = 462
local MAP_H = 231
local MAX_PINS = 32
local MAX_LIST_ROWS = 7
local MAX_CLUSTER_ROWS = 6
local MIN_ZOOM = 1
local MAX_ZOOM = 3.5

local EMPTY_TITLE = "|cfff8fafcNo active summon locations yet|r"
local PIN_RING_BG = { 0.05, 0.06, 0.09, 0.95 }
local PIN_PILL_BG = { 0.067, 0.078, 0.125, 0.96 }

-- Bound in QBM.Build from OS.MainWindow.Helpers; clearPinHover is assigned in buildMapPins.
local SetShown
local HasFocusSafe
local clearPinHover

local function clearCache()
  QBM._cache = nil
end

if type(OS.On) == "function" then
  for _, eventName in ipairs({
    "DRIVERS_CHANGED",
    "RIDER_CHANGED",
    "BLOCKLIST_CHANGED",
    "TESTMODE_CHANGED",
    "DB_READY",
  }) do
    OS.On(eventName, clearCache)
  end
end

-- ==== Shared UI, Navigation & Formatting Helpers ====

local function setTextIfChanged(fontString, text)
  if fontString._t ~= text then
    fontString._t = text
    fontString:SetText(text)
  end
end

local function applyActionBtn(btn, label, variant, enabled, theme)
  setTextIfChanged(btn.text, label)
  local enabledChanged = enabled ~= nil and btn._e ~= enabled
  if enabledChanged then
    btn._e = enabled
    if btn.SetEnabled then
      btn:SetEnabled(enabled)
    end
  end
  if variant and (btn._v ~= variant or enabledChanged) then
    btn._v = variant
    theme.ApplyButtonStyle(btn, variant, enabledChanged)
  end
end

-- Anchors opposite corners instead of a full-frame helper so minimal texture mocks work safely.
local function anchorFill(region, target)
  region:SetPoint("TOPLEFT", target, "TOPLEFT", 0, 0)
  region:SetPoint("BOTTOMRIGHT", target, "BOTTOMRIGHT", 0, 0)
end

local function refreshRide(force)
  if OS.MainWindow and OS.MainWindow.RefreshRide then
    OS.MainWindow.RefreshRide(force)
  end
end

local function openDriversFiltered(destName)
  if OS.MainWindow and OS.MainWindow.OpenDriversFiltered then
    OS.MainWindow.OpenDriversFiltered(destName)
  end
end

local function selectLocation(loc)
  if loc then
    OS.MainWindow.selectedLocationKey = loc.key
    refreshRide(true)
  end
end

local function getRideBounty()
  return (OS.Rider and OS.Rider.GetRideBounty) and OS.Rider.GetRideBounty() or nil
end

local function onListHoverEnter()
  QBM.hovering = true
end

local function endListHover()
  QBM.hovering = false
  if QBM.dirty then
    QBM.dirty = false
    refreshRide()
  end
end

local function checkListMouseLeave()
  if not (QBM.listWrap and QBM.listWrap.IsMouseOver and QBM.listWrap:IsMouseOver()) then
    endListHover()
  end
end

local function clamp(val, lo, hi)
  if val < lo then
    return lo
  elseif val > hi then
    return hi
  end
  return val
end

local getLocColors
local zeroPriceLabel
local formatSilverPrice
local applyRowActionBtn
local formatAvailText
local formatBountySummary
local showTooltip
local showReqCard
local onRowActClick
local onStripDriversClick
local onViewAllInList
local onHubRowClick

do
  local COLOR_GOLD = { 0.984, 0.749, 0.141, 1 }
  local COLOR_BLUE = { 0.22, 0.741, 0.973, 1 }
  local COLOR_AMBER = { 0.961, 0.62, 0.043, 1 }
  local COLOR_GRAY = { 0.58, 0.639, 0.722, 1 }

  function getLocColors(loc)
    if loc and loc.bestIsQr then
      return COLOR_GOLD, "|cfffbbf24"
    end
    if loc and loc.canBookNormal then
      return COLOR_BLUE, "|cff38bdf8"
    end
    if loc and loc.normalWinTier == 3 then
      return COLOR_AMBER, "|cfff59e0b"
    end
    return COLOR_GRAY, "|cff94a3b8"
  end

  function zeroPriceLabel(loc)
    return ((loc.bestIsQr and (loc.qrAvailable or loc.qrIsFree))
      or (not loc.bestIsQr and loc.normalIsFree)) and "Free" or nil
  end

  function formatSilverPrice(copper, zeroLabel)
    local amount = math.floor(OS.Num(copper, 0))
    if amount <= 0 then
      return zeroLabel or "Ask"
    end
    local gold = math.floor(amount / 10000)
    local silver = math.floor(amount % 10000 / 100)
    if gold > 0 and silver > 0 then
      return gold .. "g" .. silver .. "s"
    end
    if gold > 0 then
      return gold .. "g"
    end
    return silver > 0 and (silver .. "s") or (amount .. "c")
  end

  local function executeLocAction(loc)
    if not loc then
      return
    end
    if loc.bestIsQr or loc.canBookNormal then
      if OS.InCombat() then
        OS.Print("Finish combat before booking.")
        return
      end
      if loc.bestIsQr then
        OS.Rider.QuickRideLocation(loc.key, loc.qrPrice)
      else
        OS.Rider.QuickBookLocation(loc.key, loc.normalBookPrice)
      end
    elseif loc.normalWinTier == 3 then
      openDriversFiltered(loc.name)
    elseif loc.normalWinTier == 4 and loc.normalTopDriver then
      local chatAdapter = OS.AdapterHost and OS.AdapterHost.Get("chat")
      if chatAdapter and chatAdapter.OpenWhisper then
        chatAdapter.OpenWhisper(loc.normalTopDriver.rawName or loc.normalTopDriver.name, loc.name)
      end
    end
  end

  local function getBtnSpec(loc)
    -- Gold styling is reserved strictly for Quick Ride booking actions.
    if loc.bestIsQr then
      return "Book", "gold", true
    end
    if loc.canBookNormal then
      return "Book", "blue", true
    end
    if loc.normalWinTier == 3 then
      return "View Busy", "default", true
    end
    if loc.normalWinTier == 4 then
      return "Whisper", "default", true
    end
    return "Paused", "subtle", false
  end

  function applyRowActionBtn(btn, loc, inCombat, theme)
    local label, variant, enabled = getBtnSpec(loc)
    btn.loc = loc
    local effectiveVariant = inCombat and (loc.bestIsQr or loc.canBookNormal) and "subtle" or variant
    applyActionBtn(btn, label, effectiveVariant, enabled, theme)
  end

  function formatAvailText(loc)
    if loc.bestIsQr then
      return "|cfffbbf24QR x" .. loc.qrCount .. "|r"
    end
    if loc.canBookNormal then
      local detail = loc.freeCount > 0 and (loc.freeCount .. " open") or (loc.queuedCount .. " q'd")
      return "|cff38bdf8" .. detail .. "|r"
    end
    if loc.normalWinTier == 3 then
      return "|cfff59e0b" .. loc.busyCount .. " busy|r"
    end
    if loc.normalWinTier == 4 then
      return "|cff94a3b8" .. loc.chatCount .. " chat|r"
    end
    return "|cff94a3b8" .. loc.pausedCount .. " paused|r"
  end

  function formatBountySummary(bounty)
    if type(bounty) ~= "table" then
      return ""
    end
    local minsLeft = bounty.minsLeft
    if type(minsLeft) ~= "number" or OS.IsSecret(minsLeft) then
      local now = OS.Epoch()
      local expiresAt = OS.Num(bounty.expiresAt, 0)
      local remaining = expiresAt > 0 and (expiresAt - now) or (1800 - math.max(0, now - OS.Num(bounty.at, now)))
      minsLeft = math.max(1, math.ceil(remaining / 60))
    end
    return "Requested " .. OS.TruncUtf8(OS.Str(bounty.place, "Destination"), 22)
      .. " for " .. OS.FormatMoney(OS.Num(bounty.copper, 10000))
      .. " (" .. math.max(1, math.floor(OS.Num(minsLeft, 1))) .. "m left)"
  end

  function showTooltip(owner, loc, cluster)
    local tip = _G.GameTooltip
    if not tip or not loc then
      return
    end
    tip:SetOwner(owner, "ANCHOR_TOP")
    if cluster and #cluster.locations > 1 then
      tip:AddLine("Hub Cluster (" .. #cluster.locations .. " places)", 0.753, 0.518, 0.988)
      for idx = 1, math.min(6, #cluster.locations) do
        local entry = cluster.locations[idx]
        local status = entry.bestIsQr
          and ("QR " .. OS.FormatMoney(entry.qrPrice, "Free") .. " x" .. entry.qrCount)
          or (entry.canBookNormal
            and ("Normal " .. OS.FormatMoney(entry.normalBookPrice, entry.normalIsFree and "Free" or nil))
            or "Unavailable")
        tip:AddLine(entry.name .. " · " .. status, 0.92, 0.94, 0.98)
      end
      tip:AddLine("Click to pick hub · Right-click for drivers", 0.659, 0.333, 0.969)
    else
      tip:AddLine(loc.name, 1, 1, 1)
      if loc.qrAvailable then
        tip:AddLine("Quick Ride: " .. OS.FormatMoney(loc.qrPrice, "Free") .. " (" .. loc.qrCount .. " open)", 0.984, 0.749, 0.141)
      else
        tip:AddLine("No Quick Ride available", 0.58, 0.639, 0.722)
      end
      if loc.normalTopDriver then
        tip:AddLine(
          "Normal list: " .. OS.FormatMoney(loc.normalBookPrice, loc.normalIsFree and "Free" or nil)
            .. " (" .. loc.openBookableCount .. " open)",
          0.22, 0.741, 0.973
        )
      end
      local zeroLbl = zeroPriceLabel(loc)
      local drivers = loc.drivers
      if drivers then
        for idx = 1, math.min(4, #drivers) do
          local drv = drivers[idx]
          tip:AddLine(
            "  " .. OS.Str(drv.name, "?") .. " · "
              .. OS.FormatMoney(loc.bestIsQr and loc.qrPrice or drv.price, zeroLbl)
              .. " · Q:" .. OS.Num(drv.queue, 0),
            0.85, 0.88, 0.94
          )
        end
      end
      tip:AddLine("Click to select · Right-click for drivers", 0.659, 0.333, 0.969)
    end
    tip:Show()
  end

  function showReqCard(filterText)
    local card = QBM.reqCard
    local destBox = QBM.reqDestBox
    local priceBox = QBM.reqPriceBox
    if not card then
      return
    end
    local cleanFilter = OS.Sanitize(filterText, 40)
    setTextIfChanged(
      card.title,
      cleanFilter ~= "" and ('|cfff8fafcNo drivers for "' .. OS.TruncUtf8(cleanFilter, 22) .. '"|r') or EMPTY_TITLE
    )
    if not HasFocusSafe(destBox) then
      local currentDest = OS.Str(destBox:GetText(), "")
      if cleanFilter ~= "" and cleanFilter ~= QBM.lastPrefillFilter then
        destBox:SetText(cleanFilter)
        QBM.lastPrefillFilter = cleanFilter
      elseif currentDest == "" then
        destBox:SetText(cleanFilter ~= "" and cleanFilter or "Orgrimmar")
        QBM.lastPrefillFilter = cleanFilter
      elseif cleanFilter == "" and QBM.lastPrefillFilter ~= "" then
        if currentDest == QBM.lastPrefillFilter then
          destBox:SetText("Orgrimmar")
        end
        QBM.lastPrefillFilter = ""
      end
    end
    if not HasFocusSafe(priceBox) and OS.Str(priceBox:GetText(), "") == "" then
      priceBox:SetText("1g")
    end
    local bounty = getRideBounty()
    local cardHeight = bounty and 152 or 112
    if bounty then
      setTextIfChanged(card.bountyTxt, "|cffc084fc" .. formatBountySummary(bounty) .. "|r")
      SetShown(card.bountyBar, true)
    else
      SetShown(card.bountyBar, false)
    end
    if card._lastH ~= cardHeight then
      card._lastH = cardHeight
      card:SetHeight(cardHeight)
    end
    SetShown(card, true)
  end

  function onRowActClick(btn)
    executeLocAction(btn.loc)
  end

  function onStripDriversClick(btn)
    if btn.loc then
      openDriversFiltered(btn.loc.name)
    end
  end

  function onViewAllInList()
    QBM.CloseClusterPicker()
    OS.MainWindow.SetRideMode("qb_list")
  end

  function onHubRowClick(row, mouseBtn)
    if not row.loc then
      return
    end
    if mouseBtn == "RightButton" then
      openDriversFiltered(row.loc.name)
    else
      selectLocation(row.loc)
    end
  end
end

-- ==== Map Viewport, Zoom & Pan Controls ====

local function setZoomBtnEnabled(btn, enabled, theme)
  if btn and btn._e ~= enabled then
    btn._e = enabled
    if btn.SetEnabled then
      btn:SetEnabled(enabled)
    end
    if theme and theme.ApplyButtonStyle then
      theme.ApplyButtonStyle(btn, "default", true)
    end
  end
end

local function updateViewport(force)
  if not QBM.canvas or not QBM.tileHost then
    return
  end
  local zoom = clamp(QBM.mapZoom or 1, MIN_ZOOM, MAX_ZOOM)
  QBM.mapZoom = zoom
  QBM.panX = clamp(QBM.panX or 0, 0, math.max(0, MAP_W * (zoom - 1)))
  QBM.panY = clamp(QBM.panY or 0, 0, math.max(0, MAP_H * (zoom - 1)))

  local prevZoom = QBM._lastVpZ
  local prevOfficial = QBM._lastVpOff
  if not force
    and prevZoom == zoom
    and QBM._lastVpX == QBM.panX
    and QBM._lastVpY == QBM.panY
    and prevOfficial == QBM.officialMapLoaded
  then
    return
  end
  QBM._lastVpZ = zoom
  QBM._lastVpX = QBM.panX
  QBM._lastVpY = QBM.panY
  QBM._lastVpOff = QBM.officialMapLoaded

  local zoomChanged = force or prevZoom ~= zoom
  if zoomChanged then
    QBM.tileHost:SetSize(MAP_W * zoom, MAP_H * zoom)
  end
  QBM.tileHost:ClearAllPoints()
  QBM.tileHost:SetPoint("TOPLEFT", QBM.canvas, "TOPLEFT", -QBM.panX, QBM.panY)

  if QBM._lastTileZoom ~= zoom then
    QBM._lastTileZoom = zoom
    for idx = 1, #QBM.mapTiles do
      local tile = QBM.mapTiles[idx]
      if tile and tile._x0 ~= nil and tile:IsShown() then
        tile:ClearAllPoints()
        tile:SetPoint("TOPLEFT", QBM.tileHost, "TOPLEFT", tile._x0 * zoom, -tile._y0 * zoom)
        tile:SetSize(tile._w0 * zoom, tile._h0 * zoom)
      end
    end
  end

  if QBM.fallbackLabels and (zoomChanged or prevOfficial ~= QBM.officialMapLoaded) then
    local showFallback = not QBM.officialMapLoaded and (zoom <= MIN_ZOOM + 0.01)
    for idx = 1, #QBM.fallbackLabels do
      SetShown(QBM.fallbackLabels[idx], showFallback)
    end
  end

  if zoomChanged then
    setZoomBtnEnabled(QBM.zoomInBtn, zoom < MAX_ZOOM - 0.01, Theme)
    setZoomBtnEnabled(QBM.zoomOutBtn, zoom > MIN_ZOOM + 0.01, Theme)
    if QBM.zoomResetBtn then
      local zoomed = zoom > MIN_ZOOM + 0.01
      setTextIfChanged(QBM.zoomResetBtn.text, zoomed and string.format("%.1fx", zoom) or "1x")
      SetShown(QBM.zoomResetBtn, zoomed)
    end
  end
end

local function getCursorCanvasPos()
  if type(GetCursorPosition) ~= "function" or not QBM.canvas then
    return nil, nil
  end
  local ok, rawX, rawY = pcall(GetCursorPosition)
  if not ok then
    return nil, nil
  end
  local cx = OS.OptNum(rawX)
  local cy = OS.OptNum(rawY)
  local scale = Theme.SafeNum(QBM.canvas, "GetEffectiveScale") or 1
  if cx and cy and scale > 0 then
    return cx / scale, cy / scale
  end
  return nil, nil
end

local function getCursorRelativePos()
  local cx, cy = getCursorCanvasPos()
  if not cx then
    return MAP_W * 0.5, MAP_H * 0.5
  end
  local left = Theme.SafeNum(QBM.canvas, "GetLeft")
  local top = Theme.SafeNum(QBM.canvas, "GetTop")
  if left and top then
    return clamp(cx - left, 0, MAP_W), clamp(top - cy, 0, MAP_H)
  end
  return MAP_W * 0.5, MAP_H * 0.5
end

local function getSelectedAnchor()
  local mainWindow = OS.MainWindow
  local selectedKey = mainWindow and mainWindow.selectedLocationKey
  if selectedKey and QBM._lastClusters then
    for idx = 1, #QBM._lastClusters do
      local cluster = QBM._lastClusters[idx]
      for locIdx = 1, #cluster.locations do
        if cluster.locations[locIdx].key == selectedKey then
          local px = cluster.x - (QBM.panX or 0)
          local py = cluster.y - (QBM.panY or 0)
          if px >= 0 and px <= MAP_W and py >= 0 and py <= MAP_H then
            return px, py
          end
        end
      end
    end
  end
  return MAP_W * 0.5, MAP_H * 0.5
end

function QBM.CloseClusterPicker()
  QBM.clusterPopOpen = false
  if QBM.clusterPop then
    QBM.clusterPop:Hide()
  end
end

local function repositionPins()
  if not QBM.pins or not QBM.canvas then
    return
  end
  local panX = QBM.panX or 0
  local panY = QBM.panY or 0
  for idx = 1, MAX_PINS do
    local pin = QBM.pins[idx]
    local cluster = pin and pin.cluster
    if cluster then
      local px = cluster.x - panX
      local py = cluster.y - panY
      if px >= -28 and px <= MAP_W + 28 and py >= -28 and py <= MAP_H + 28 then
        if pin._lastX ~= px or pin._lastY ~= py then
          pin._lastX, pin._lastY = px, py
          pin:ClearAllPoints()
          pin:SetPoint("CENTER", QBM.canvas, "TOPLEFT", px, -py)
        end
        SetShown(pin, true)
      elseif pin:IsShown() then
        if clearPinHover then
          clearPinHover(pin)
        end
        SetShown(pin, false)
      end
    end
  end
end

function QBM.SetMapZoom(targetZoom, anchorX, anchorY)
  local prevZoom = clamp(QBM.mapZoom or 1, MIN_ZOOM, MAX_ZOOM)
  local zoom = clamp(OS.Num(targetZoom, 1), MIN_ZOOM, MAX_ZOOM)
  if zoom <= MIN_ZOOM + 0.01 then
    zoom = MIN_ZOOM
  end
  local ax = OS.OptNum(anchorX)
  local ay = OS.OptNum(anchorY)
  if ax and ay then
    ax = clamp(ax, 0, MAP_W)
    ay = clamp(ay, 0, MAP_H)
  else
    ax, ay = getSelectedAnchor()
  end
  local worldX = ((QBM.panX or 0) + ax) / prevZoom
  local worldY = ((QBM.panY or 0) + ay) / prevZoom
  QBM.mapZoom = zoom
  if zoom <= MIN_ZOOM then
    QBM.panX, QBM.panY = 0, 0
  else
    QBM.panX = clamp(worldX * zoom - ax, 0, math.max(0, MAP_W * (zoom - 1)))
    QBM.panY = clamp(worldY * zoom - ay, 0, math.max(0, MAP_H * (zoom - 1)))
  end
  if zoom ~= prevZoom then
    QBM.CloseClusterPicker()
  end
  updateViewport()
  if QBM.mapWrap and QBM.mapWrap:IsShown() then
    refreshRide(true)
  end
end

function QBM.ZoomBy(delta, anchorX, anchorY)
  QBM.SetMapZoom((QBM.mapZoom or 1) + OS.Num(delta, 0), anchorX, anchorY)
end

function QBM.ResetMapZoom()
  QBM.SetMapZoom(1)
end

-- ==== Azeroth (947) Projection & Official Tile Loader ====

do
  local AZEROTH_MAP_ID = 947
  local CROP_X0 = 0.06
  local CROP_X1 = 0.94
  local CROP_Y0 = 0.1
  local CROP_Y1 = 0.88
  local CROP_W = CROP_X1 - CROP_X0
  local CROP_H = CROP_Y1 - CROP_Y0

  local PROJ_CACHE_MAX = 512
  local projCache = {}
  local projCount = 0

  local function isPosNum(val)
    return not OS.IsSecret(val) and type(val) == "number" and val > 0
  end

  local function isValidUV(u, v)
    return type(u) == "number" and type(v) == "number"
      and u == u and v == v
      and u >= 0 and u <= 1 and v >= 0 and v <= 1
      and not (u == 0 and v == 0)
  end

  local function putProjCache(key, val)
    if projCount >= PROJ_CACHE_MAX then
      projCache = {}
      projCount = 0
    end
    projCache[key] = val
    projCount = projCount + 1
  end

  function QBM.ProjectToCroppedAzeroth(mapID, x, y)
    if OS.IsSecret(mapID) or OS.IsSecret(x) or OS.IsSecret(y) then
      return nil, nil
    end
    local id = math.floor(OS.Num(mapID, 0))
    if id <= 0 or not isValidUV(x, y) then
      return nil, nil
    end

    local azX, azY, cacheKey
    if id == AZEROTH_MAP_ID then
      azX, azY = x, y
    else
      cacheKey = (id * 1001 + math.floor(x * 1000)) * 1001 + math.floor(y * 1000)
      local cached = projCache[cacheKey]
      if cached ~= nil then
        if cached == false then
          return nil, nil
        end
        return cached[1], cached[2]
      end
      local cmap = C_Map
      if type(cmap) ~= "table"
        or type(cmap.GetWorldPosFromMapPos) ~= "function"
        or type(cmap.GetMapPosFromWorldPos) ~= "function"
      then
        return nil, nil
      end
      local ok1, contID, worldPos = pcall(cmap.GetWorldPosFromMapPos, id, Theme.Vec2(x, y))
      if not ok1 or OS.IsSecret(contID) or OS.IsSecret(worldPos) then
        return nil, nil
      end
      if not contID or not worldPos then
        putProjCache(cacheKey, false)
        return nil, nil
      end
      local ok2, _, azPos = pcall(cmap.GetMapPosFromWorldPos, contID, worldPos, AZEROTH_MAP_ID)
      if not ok2 or OS.IsSecret(azPos) then
        return nil, nil
      end
      if type(azPos) ~= "table" or type(azPos.GetXY) ~= "function" then
        putProjCache(cacheKey, false)
        return nil, nil
      end
      local ok3, rx, ry = pcall(azPos.GetXY, azPos)
      if not ok3 or OS.IsSecret(rx) or OS.IsSecret(ry) then
        return nil, nil
      end
      if not isValidUV(rx, ry) then
        putProjCache(cacheKey, false)
        return nil, nil
      end
      azX, azY = rx, ry
    end

    local cx = (azX - CROP_X0) / CROP_W
    local cy = (azY - CROP_Y0) / CROP_H
    if cx < -0.05 or cx > 1.05 or cy < -0.05 or cy > 1.05 then
      if cacheKey then
        putProjCache(cacheKey, false)
      end
      return nil, nil
    end
    cx = clamp(cx, 0.02, 0.98)
    cy = clamp(cy, 0.02, 0.98)
    if cacheKey then
      putProjCache(cacheKey, { cx, cy })
    end
    return cx, cy
  end

  function QBM.LoadOfficialMap()
    if not QBM.canvas then
      return false
    end
    local loaded = false
    local tileCount = 0
    local cmap = C_Map
    if type(cmap) == "table"
      and type(cmap.GetMapArtLayers) == "function"
      and type(cmap.GetMapArtLayerTextures) == "function"
    then
      local okLayers, layers = pcall(cmap.GetMapArtLayers, AZEROTH_MAP_ID)
      if okLayers and not OS.IsSecret(layers) and type(layers) == "table"
        and not OS.IsSecret(layers[1]) and type(layers[1]) == "table"
      then
        local layer = layers[1]
        local lw = layer.layerWidth
        local lh = layer.layerHeight
        local tw = layer.tileWidth
        local th = layer.tileHeight
        if isPosNum(lw) and isPosNum(lh) and isPosNum(tw) and isPosNum(th) then
          local okTex, textures = pcall(cmap.GetMapArtLayerTextures, AZEROTH_MAP_ID, 1)
          if okTex and not OS.IsSecret(textures) and type(textures) == "table" and #textures > 0 then
            local cols = math.ceil(lw / tw)
            local rows = math.ceil(lh / th)
            if cols > 0 and rows > 0 and cols * rows <= 64 then
              local offX = CROP_X0 * lw
              local offY = CROP_Y0 * lh
              local scaleX = MAP_W / (CROP_W * lw)
              local scaleY = MAP_H / (CROP_H * lh)
              local host = QBM.tileHost or QBM.canvas
              for rIdx = 1, rows do
                for cIdx = 1, cols do
                  local tex = textures[(rIdx - 1) * cols + cIdx]
                  if not OS.IsSecret(tex) and (type(tex) == "number" or (type(tex) == "string" and tex ~= "")) then
                    local rawX0 = ((cIdx - 1) * tw - offX) * scaleX
                    local rawY0 = ((rIdx - 1) * th - offY) * scaleY
                    local rawX1 = rawX0 + tw * scaleX
                    local rawY1 = rawY0 + th * scaleY
                    local x0 = math.max(0, rawX0)
                    local y0 = math.max(0, rawY0)
                    local x1 = math.min(MAP_W, rawX1)
                    local y1 = math.min(MAP_H, rawY1)
                    if x1 > x0 + 0.01 and y1 > y0 + 0.01 then
                      tileCount = tileCount + 1
                      local tile = QBM.mapTiles[tileCount] or host:CreateTexture(nil, "BACKGROUND", nil, 0)
                      QBM.mapTiles[tileCount] = tile
                      tile:SetTexture(tex)
                      tile:ClearAllPoints()
                      tile._x0, tile._y0, tile._w0, tile._h0 = x0, y0, x1 - x0, y1 - y0
                      tile:SetPoint("TOPLEFT", host, "TOPLEFT", x0, -y0)
                      tile:SetSize(tile._w0, tile._h0)
                      if tile.SetTexCoord then
                        local spanX = rawX1 - rawX0
                        local spanY = rawY1 - rawY0
                        tile:SetTexCoord(
                          (x0 - rawX0) / spanX,
                          (x1 - rawX0) / spanX,
                          (y0 - rawY0) / spanY,
                          (y1 - rawY0) / spanY
                        )
                      end
                      tile:Show()
                    end
                  end
                end
              end
              loaded = tileCount > 0
            end
          end
        end
      end
    end
    for idx = tileCount + 1, #QBM.mapTiles do
      QBM.mapTiles[idx]:Hide()
    end
    QBM.officialMapLoaded = loaded
    SetShown(QBM.fallbackMapTex, not loaded)
    QBM._lastTileZoom = nil
    updateViewport(true)
    return loaded
  end
end

-- ==== Hub Clustering & Repulsion ====

do
  local CLUSTER_RADIUS = 22
  local REPEL_MIN_DIST = 34
  local REPEL_MAX_STEP = 6

  function QBM.ComputeClusters(locs, width, height, pxMap, pyMap)
    local w = width or MAP_W
    local h = height or MAP_H
    local clusters = {}
    local unmapped = {}
    local radiusSq = CLUSTER_RADIUS * CLUSTER_RADIUS

    if locs then
      for idx = 1, #locs do
        local loc = locs[idx]
        local ax = pxMap and pxMap[loc] ~= nil and pxMap[loc] or loc.ax
        local ay = pyMap and pyMap[loc] ~= nil and pyMap[loc] or loc.ay
        if ax == nil or ay == nil then
          unmapped[#unmapped + 1] = loc
        else
          local px = ax * w
          local py = ay * h
          local target = nil
          for cIdx = 1, #clusters do
            local cl = clusters[cIdx]
            local dx = px - cl.seedX
            local dy = py - cl.seedY
            if dx * dx + dy * dy <= radiusSq then
              target = cl
              break
            end
          end
          if target then
            target.locations[#target.locations + 1] = loc
          elseif #clusters < MAX_PINS then
            clusters[#clusters + 1] = {
              seedX = px,
              seedY = py,
              x = px,
              y = py,
              primary = loc,
              locations = { loc },
            }
          else
            unmapped[#unmapped + 1] = loc
          end
        end
      end
    end

    -- Pairwise repulsion keeps nearby hub pins legible without overlapping price pills.
    local minDistSq = REPEL_MIN_DIST * REPEL_MIN_DIST
    for i = 1, #clusters do
      for j = i + 1, #clusters do
        local a = clusters[i]
        local b = clusters[j]
        local dx = b.x - a.x
        local dy = b.y - a.y
        local d2 = dx * dx + dy * dy
        if d2 > 0.0001 and d2 < minDistSq then
          local dist = math.sqrt(d2)
          local step = math.min(REPEL_MAX_STEP, (REPEL_MIN_DIST - dist) * 0.5)
          local nx = dx / dist
          local ny = dy / dist
          a.x = a.x - nx * step
          a.y = a.y - ny * step
          b.x = b.x + nx * step
          b.y = b.y + ny * step
        end
      end
    end

    local padL, padR, padT, padB = 28, 28, 18, 27
    for idx = 1, #clusters do
      local cl = clusters[idx]
      cl.x = clamp(cl.x, padL, math.max(padL, w - padR))
      cl.y = clamp(cl.y, padT, math.max(padT, h - padB))
    end
    return clusters, unmapped
  end
end

-- ==== UI Sub-Builders & QBM.Build ====

local buildListView
local buildMapPins
local buildClusterPicker
local buildMapView
local buildRequestCard

do
  local function onListRowEnter(row)
    QBM.hovering = true
    showTooltip(row, row.loc, nil)
  end

  local function onListRowLeave()
    if _G.GameTooltip then
      _G.GameTooltip:Hide()
    end
    checkListMouseLeave()
  end

  function buildListView(parent, helpers, theme)
    local listWrap = CreateFrame("Frame", nil, parent)
    listWrap:SetSize(464, 262)
    listWrap:SetPoint("TOPLEFT", parent, "TOPLEFT", 8, -72)
    listWrap:EnableMouse(true)
    if listWrap.EnableMouseWheel then
      listWrap:EnableMouseWheel(true)
    end
    listWrap:SetScript("OnEnter", onListHoverEnter)
    listWrap:SetScript("OnLeave", checkListMouseLeave)
    listWrap:SetScript("OnHide", function()
      QBM.hovering, QBM.dirty = false, false
    end)
    listWrap:SetScript("OnMouseWheel", function(_, delta)
      OS.MainWindow.qbScrollOffset = math.max(0, (OS.MainWindow.qbScrollOffset or 0) - (delta or 0))
      refreshRide(true)
    end)

    QBM.colHdrs = {
      helpers.MakeLabel(listWrap, "|cff94a3b8Destination|r", "GameFontDisableSmall", 24, -1),
      helpers.MakeLabel(listWrap, "|cff94a3b8Availability|r", "GameFontDisableSmall", 184, -1),
      helpers.MakeLabel(listWrap, "|cff94a3b8Fair Price|r", "GameFontDisableSmall", 296, -1),
      helpers.MakeLabel(listWrap, "|cff94a3b8Action|r", "GameFontDisableSmall", 392, -1),
    }

    QBM.rows = {}
    for idx = 1, MAX_LIST_ROWS do
      local row = CreateFrame("Button", nil, listWrap, "BackdropTemplate")
      row:SetSize(464, 30)
      row:SetPoint("TOPLEFT", listWrap, "TOPLEFT", 0, -16 - (idx - 1) * 33)
      row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
      theme.ApplyCard(row, false)

      local dot = row:CreateTexture(nil, "OVERLAY")
      dot:SetSize(8, 8)
      dot:SetPoint("LEFT", row, "LEFT", 9, 0)
      row.dot = dot

      row.actBtn = helpers.MakeBtn(row, "Book", 80, 22, onRowActClick, "default", "Book", "Quick Ride or normal booking.")
      row.actBtn:SetPoint("RIGHT", row, "RIGHT", -5, 0)
      if row.actBtn.HookScript then
        row.actBtn:HookScript("OnEnter", onListHoverEnter)
        row.actBtn:HookScript("OnLeave", checkListMouseLeave)
      end

      row.priceTxt = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
      row.priceTxt:SetPoint("RIGHT", row.actBtn, "LEFT", -10, 0)
      row.availTxt = helpers.MakeClip(row, "", "GameFontHighlightSmall", 184, nil, nil, nil, -162)
      row.nameTxt = helpers.MakeClip(row, "", "GameFontHighlight", 24, nil, nil, nil, -284)

      row:SetScript("OnClick", onHubRowClick)
      row:SetScript("OnEnter", onListRowEnter)
      row:SetScript("OnLeave", onListRowLeave)
      row:SetScript("OnHide", theme.OwnedTip)
      row:Hide()
      QBM.rows[idx] = row
    end

    QBM.listScroll = theme.CreateScrollbar(listWrap, 8, 228, function(offset)
      OS.MainWindow.qbScrollOffset = offset
      refreshRide(true)
    end)
    QBM.listScroll:SetPoint("TOPRIGHT", listWrap, "TOPRIGHT", 0, -16)
    if QBM.listScroll.HookScript then
      QBM.listScroll:HookScript("OnEnter", onListHoverEnter)
      QBM.listScroll:HookScript("OnLeave", checkListMouseLeave)
    end

    QBM.footerTxt = helpers.MakeClip(listWrap, "", "GameFontDisableSmall", 4, -248, nil, nil, -4)
    listWrap:Hide()
    QBM.listWrap = listWrap
  end
end

do
  local PIN_HOVER_BORDER = { 0.88, 0.66, 1, 1 }

  local function applyPinHoverVisual(pin, t)
    local baseSz = pin._baseSz or 22
    local iconSz = (baseSz - 4) * (1 + t * 0.18)
    local glowSz = baseSz + 14 + t * 14
    pin.icon:SetSize(iconSz, iconSz)
    pin.glow:SetSize(glowSz, glowSz)
    if pin.glow.SetVertexColor then
      pin.glow:SetVertexColor(0.72, 0.42, 1, 0.14 + t * 0.62)
    end
    local hi = t > 0.05
    if pin._hoverBdHi ~= hi then
      pin._hoverBdHi = hi
      local border = hi and PIN_HOVER_BORDER or (pin._pbgBorder or (Theme and Theme.PALETTE.voidPurpleLight))
      pin._lastPbgBd = border
      if Theme and Theme.PaintBackdrop then
        -- 3-arg call updates border color in place without rebuilding the backdrop.
        Theme.PaintBackdrop(pin.pbg, PIN_PILL_BG, border)
      end
    end
  end

  local function pinHoverOnUpdate(pin, dt)
    local step = (type(dt) == "number" and dt > 0 and dt < 0.25 and dt or 0.016) / 0.12
    if pin._hoverGoal > pin._hoverT then
      pin._hoverT = math.min(1, pin._hoverT + step)
    elseif pin._hoverGoal < pin._hoverT then
      pin._hoverT = math.max(0, pin._hoverT - step)
    end
    applyPinHoverVisual(pin, pin._hoverT)
    if pin._hoverT == pin._hoverGoal then
      pin:SetScript("OnUpdate", nil)
    end
  end

  local function onPinClick(pin, mouseBtn)
    if not pin.cluster then
      return
    end
    if mouseBtn == "RightButton" then
      openDriversFiltered(pin.cluster.primary.name)
      return
    end
    if #pin.cluster.locations > 1 then
      QBM.clusterPopOpen = true
      local selectedKey = OS.MainWindow.selectedLocationKey
      local hasSelected = false
      for idx = 1, #pin.cluster.locations do
        if pin.cluster.locations[idx].key == selectedKey then
          hasSelected = true
          break
        end
      end
      if hasSelected then
        refreshRide(true)
      else
        selectLocation(pin.cluster.primary)
      end
    else
      QBM.CloseClusterPicker()
      selectLocation(pin.cluster.primary)
    end
  end

  local function onPinEnter(pin)
    pin._hoverGoal = 1
    if pin.SetScript then
      pin:SetScript("OnUpdate", pinHoverOnUpdate)
    end
    if pin.cluster then
      showTooltip(pin, pin.cluster.primary, pin.cluster)
    end
  end

  local function onPinLeave(pin)
    pin._hoverGoal = 0
    if pin.SetScript then
      pin:SetScript("OnUpdate", pinHoverOnUpdate)
    end
    if _G.GameTooltip then
      _G.GameTooltip:Hide()
    end
  end

  clearPinHover = function(pin)
    if pin._hoverGoal ~= 0 or pin._hoverT ~= 0 or pin._hoverBdHi then
      pin._hoverGoal, pin._hoverT = 0, 0
      if pin.SetScript then
        pin:SetScript("OnUpdate", nil)
      end
      applyPinHoverVisual(pin, 0)
    end
    Theme.OwnedTip(pin)
  end

  function buildMapPins(canvas, theme)
    local palette = theme.PALETTE
    local shadowColor = { 0.02, 0.02, 0.05, 0.78 }
    QBM.pins = {}
    for idx = 1, MAX_PINS do
      local pin = CreateFrame("Button", nil, canvas)
      pin:SetSize(24, 24)
      pin:RegisterForClicks("LeftButtonUp", "RightButtonUp")

      local ring = CreateFrame("Frame", nil, pin, "BackdropTemplate")
      anchorFill(ring, pin)
      theme.PaintBackdrop(ring, PIN_RING_BG, palette.slateBorder, "pill")

      local glow = ring:CreateTexture(nil, "BACKGROUND", nil, -1)
      glow:SetTexture("Interface\\Cooldown\\star4")
      if glow.SetBlendMode then
        glow:SetBlendMode("ADD")
      end
      if glow.SetVertexColor then
        glow:SetVertexColor(0.68, 0.36, 1, 0.14)
      end
      glow:SetSize(38, 38)
      glow:SetPoint("CENTER", ring, "CENTER", 0, 0)

      local icon = ring:CreateTexture(nil, "ARTWORK")
      icon:SetTexture(theme.ASSETS.logo64)
      icon:SetSize(18, 18)
      icon:SetPoint("CENTER", ring, "CENTER", 0, 0)

      local shadow = pin:CreateTexture(nil, "BACKGROUND", nil, -2)
      if theme.SetSolid then
        theme.SetSolid(shadow, shadowColor)
      end

      local pbg = CreateFrame("Frame", nil, pin, "BackdropTemplate")
      pbg:SetSize(38, 14)
      pbg:SetPoint("TOP", pin, "BOTTOM", 0, -1)
      theme.PaintBackdrop(pbg, PIN_PILL_BG, palette.voidPurpleLight, "pill")
      shadow:SetPoint("TOPLEFT", pbg, "TOPLEFT", 1, -1)
      shadow:SetPoint("BOTTOMRIGHT", pbg, "BOTTOMRIGHT", 1, -2)

      local ptxt = pbg:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      ptxt:SetPoint("CENTER", 0, 0)

      local bbg = CreateFrame("Frame", nil, pin, "BackdropTemplate")
      bbg:SetSize(15, 12)
      bbg:SetPoint("TOPRIGHT", pin, "TOPRIGHT", 5, 4)
      theme.PaintBackdrop(bbg, { 0.31, 0.145, 0.62, 0.96 }, palette.runeLavender, "pill")

      local btxt = bbg:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      btxt:SetPoint("CENTER", 0, 0)

      pin.ring, pin.icon, pin.glow, pin.pbg, pin.ptxt, pin.bbg, pin.btxt = ring, icon, glow, pbg, ptxt, bbg, btxt
      pin._hoverGoal, pin._hoverT, pin._hoverBdHi = 0, 0, false
      pin:SetScript("OnClick", onPinClick)
      pin:SetScript("OnEnter", onPinEnter)
      pin:SetScript("OnLeave", onPinLeave)
      pin:SetScript("OnHide", clearPinHover)
      pin:Hide()
      QBM.pins[idx] = pin
    end
  end
end

do
  local function onClusterRowEnter(row)
    if row.hl then
      row.hl:Show()
    end
    if row.loc then
      showTooltip(row, row.loc, nil)
    end
  end

  local function onClusterRowLeave(row)
    if row.hl then
      row.hl:Hide()
    end
    if _G.GameTooltip then
      _G.GameTooltip:Hide()
    end
  end

  local function onClusterRowHide(row)
    if row.hl then
      row.hl:Hide()
    end
    Theme.OwnedTip(row)
  end

  function buildClusterPicker(canvas, overlayLevel, helpers, theme)
    local palette = theme.PALETTE
    local pop = CreateFrame("Frame", nil, canvas, "BackdropTemplate")
    pop:SetSize(248, 86)
    pop:EnableMouse(true)
    if pop.SetFrameLevel then
      pop:SetFrameLevel(overlayLevel + 10)
    end
    theme.ApplyPanelFrame(pop, palette.voidPurpleLight)

    pop.title = helpers.MakeClip(pop, "Pick a destination", "GameFontNormalSmall", 10, -7, nil, nil, -28)
    pop.closeBtn = helpers.MakeBtn(pop, "X", 18, 18, QBM.CloseClusterPicker, "danger", "Close", "Close hub picker.")
    pop.closeBtn:SetPoint("TOPRIGHT", pop, "TOPRIGHT", -6, -5)

    pop.rows = {}
    for idx = 1, MAX_CLUSTER_ROWS do
      local row = CreateFrame("Button", nil, pop, "BackdropTemplate")
      row:SetSize(232, 24)
      row:SetPoint("TOPLEFT", pop, "TOPLEFT", 8, -26 - (idx - 1) * 25)
      row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
      theme.ApplyCard(row, false)

      local hl = row:CreateTexture(nil, "OVERLAY", nil, 1)
      hl:SetTexture(theme.WOW.questHl)
      if hl.SetBlendMode then
        hl:SetBlendMode("ADD")
      end
      hl:SetPoint("TOPLEFT", row, "TOPLEFT", 2, -2)
      hl:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -2, 2)
      hl:Hide()
      row.hl = hl

      local dot = row:CreateTexture(nil, "OVERLAY", nil, 2)
      dot:SetSize(6, 6)
      dot:SetPoint("LEFT", row, "LEFT", 8, 0)
      row.dot = dot

      row.priceTxt = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
      row.priceTxt:SetPoint("RIGHT", row, "RIGHT", -8, 0)
      row.nameTxt = helpers.MakeClip(row, "", "GameFontHighlightSmall", 19, nil, row.priceTxt, "LEFT", -6)

      row:SetScript("OnClick", onHubRowClick)
      row:SetScript("OnEnter", onClusterRowEnter)
      row:SetScript("OnLeave", onClusterRowLeave)
      row:SetScript("OnHide", onClusterRowHide)
      row:Hide()
      pop.rows[idx] = row
    end

    pop.moreBtn = helpers.MakeBtn(
      pop, "View all in List", 232, 18, onViewAllInList, "subtle",
      "View all in List", "Open list view for all hubs in this cluster."
    )
    pop.moreBtn:SetPoint("TOPLEFT", pop, "TOPLEFT", 8, -26)
    pop.moreBtn:Hide()
    pop:Hide()
    QBM.clusterPop = pop
  end
end

do
  local ZOOM_STEP = 0.5

  local function buildMapStrip(mapWrap, helpers, theme)
    local palette = theme.PALETTE
    local strip = helpers.MakeCard(mapWrap, 464, 27, 0, -235, palette.bannerBg, palette.stoneBorder)
    strip.line1 = helpers.MakeClip(strip, "Select a hub pin on the map", "GameFontHighlightSmall", 8, -2, nil, nil, -148)
    strip.line2 = helpers.MakeClip(strip, "", "GameFontDisableSmall", 8, -14, nil, nil, -148)
    strip.drvBtn = helpers.MakeBtn(
      strip, "Drivers", 52, 21, onStripDriversClick, "default",
      "View Drivers", "Open full driver list for this hub."
    )
    strip.drvBtn:SetPoint("RIGHT", strip, "RIGHT", -90, 0)
    strip.actBtn = helpers.MakeBtn(
      strip, "Select", 80, 21, onRowActClick, "subtle",
      "Book", "Quick Ride or normal booking."
    )
    strip.actBtn:SetPoint("RIGHT", strip, "RIGHT", -5, 0)
    return strip
  end

  function buildMapView(parent, helpers, theme)
    local palette = theme.PALETTE
    local mapWrap = CreateFrame("Frame", nil, parent)
    mapWrap:SetSize(464, 262)
    mapWrap:SetPoint("TOPLEFT", parent, "TOPLEFT", 8, -72)

    local mapCard = helpers.MakeCard(mapWrap, 464, 233, 0, 0, { 0.043, 0.051, 0.078, 0.98 }, palette.stoneBorder)
    local canvas = CreateFrame("Frame", nil, mapCard)
    canvas:SetSize(MAP_W, MAP_H)
    canvas:SetPoint("TOPLEFT", mapCard, "TOPLEFT", 1, -1)
    canvas:EnableMouse(true)
    if canvas.EnableMouseWheel then
      canvas:EnableMouseWheel(true)
    end
    if canvas.SetClipsChildren then
      canvas:SetClipsChildren(true)
    end

    local dragActive, dragStartX, dragStartY, dragLastX, dragLastY, dragStartPanX, dragStartPanY
    local function stopMapDrag()
      if dragActive then
        dragActive = nil
        canvas:SetScript("OnUpdate", nil)
      end
    end

    local function dragOnUpdate()
      if not dragActive then
        stopMapDrag()
        return
      end
      if type(IsMouseButtonDown) == "function" then
        local ok, down = pcall(IsMouseButtonDown, "LeftButton")
        if ok and not OS.IsSecret(down) and not down then
          stopMapDrag()
          return
        end
      end
      local cx, cy = getCursorCanvasPos()
      if not cx or not cy then
        return
      end
      if cx == dragLastX and cy == dragLastY then
        return
      end
      dragLastX, dragLastY = cx, cy
      local zoom = QBM.mapZoom or 1
      QBM.panX = clamp(dragStartPanX - (cx - dragStartX), 0, math.max(0, MAP_W * (zoom - 1)))
      QBM.panY = clamp(dragStartPanY + (cy - dragStartY), 0, math.max(0, MAP_H * (zoom - 1)))
      updateViewport()
      repositionPins()
    end

    canvas:SetScript("OnMouseWheel", function(_, delta)
      local ax, ay = getCursorRelativePos()
      QBM.ZoomBy((delta or 0) > 0 and ZOOM_STEP or -ZOOM_STEP, ax, ay)
    end)
    canvas:SetScript("OnMouseDown", function(_, mouseBtn)
      if mouseBtn ~= "LeftButton" then
        return
      end
      if QBM.clusterPopOpen then
        QBM.CloseClusterPicker()
      end
      if (QBM.mapZoom or 1) <= 1.01 then
        return
      end
      local cx, cy = getCursorCanvasPos()
      if not cx or not cy then
        return
      end
      dragActive, dragStartX, dragStartY, dragLastX, dragLastY, dragStartPanX, dragStartPanY =
        true, cx, cy, cx, cy, QBM.panX or 0, QBM.panY or 0
      canvas:SetScript("OnUpdate", dragOnUpdate)
    end)
    canvas:SetScript("OnMouseUp", stopMapDrag)
    canvas:SetScript("OnHide", stopMapDrag)
    QBM._stopMapDrag = stopMapDrag

    local tileHost = CreateFrame("Frame", nil, canvas)
    tileHost:SetSize(MAP_W, MAP_H)
    tileHost:SetPoint("TOPLEFT", canvas, "TOPLEFT", 0, 0)
    if tileHost.SetClipsChildren then
      tileHost:SetClipsChildren(true)
    end
    QBM.tileHost = tileHost

    local fallbackTex = tileHost:CreateTexture(nil, "BACKGROUND", nil, -1)
    fallbackTex:SetTexture(theme.WOW.rockBg)
    anchorFill(fallbackTex, tileHost)
    QBM.fallbackMapTex = fallbackTex

    QBM.fallbackLabels = {
      helpers.MakeLabel(canvas, "|cff64748bKalimdor|r", "GameFontDisableSmall", 8, -6),
      helpers.MakeLabel(canvas, "|cff64748bEastern Kingdoms|r", "GameFontDisableSmall", 362, -6),
    }

    buildMapPins(canvas, theme)

    local overlayLevel = (theme.SafeNum(canvas, "GetFrameLevel") or 1) + 20
    QBM.unmappedBtn = helpers.MakeBtn(
      canvas, "+0 other", 66, 18, onViewAllInList, "subtle",
      "Other Locations", "Open list view for hubs outside the map."
    )
    QBM.unmappedBtn:SetPoint("BOTTOMRIGHT", canvas, "BOTTOMRIGHT", -6, 6)
    if QBM.unmappedBtn.SetFrameLevel then
      QBM.unmappedBtn:SetFrameLevel(overlayLevel)
    end
    QBM.unmappedBtn:Hide()

    QBM.zoomInBtn = helpers.MakeBtn(
      canvas, "+", 22, 20, function() QBM.ZoomBy(ZOOM_STEP) end, "default",
      "Zoom In", "Zoom in on the map (or scroll wheel)."
    )
    QBM.zoomInBtn:SetPoint("TOPRIGHT", canvas, "TOPRIGHT", -6, -6)
    if QBM.zoomInBtn.SetFrameLevel then
      QBM.zoomInBtn:SetFrameLevel(overlayLevel)
    end

    QBM.zoomOutBtn = helpers.MakeBtn(
      canvas, "-", 22, 20, function() QBM.ZoomBy(-ZOOM_STEP) end, "default",
      "Zoom Out", "Zoom out on the map."
    )
    QBM.zoomOutBtn:SetPoint("RIGHT", QBM.zoomInBtn, "LEFT", -3, 0)
    if QBM.zoomOutBtn.SetFrameLevel then
      QBM.zoomOutBtn:SetFrameLevel(overlayLevel)
    end

    QBM.zoomResetBtn = helpers.MakeBtn(
      canvas, "1x", 36, 20, QBM.ResetMapZoom, "subtle",
      "Reset Zoom", "Return to full Azeroth view (1x)."
    )
    QBM.zoomResetBtn:SetPoint("RIGHT", QBM.zoomOutBtn, "LEFT", -3, 0)
    if QBM.zoomResetBtn.SetFrameLevel then
      QBM.zoomResetBtn:SetFrameLevel(overlayLevel)
    end
    QBM.zoomResetBtn:Hide()

    buildClusterPicker(canvas, overlayLevel, helpers, theme)

    QBM.strip = buildMapStrip(mapWrap, helpers, theme)
    QBM.canvas = canvas
    updateViewport()
    mapWrap:Hide()
    QBM.mapWrap = mapWrap
  end
end

do
  function buildRequestCard(parent, helpers, theme)
    local palette = theme.PALETTE
    local card = helpers.MakeCard(parent, 380, 112, 50, -184, palette.obsidian, palette.voidPurpleLight)
    theme.ApplyPanelFrame(card, palette.voidPurpleLight)
    if parent.GetFrameLevel and card.SetFrameLevel then
      card:SetFrameLevel((theme.SafeNum(parent, "GetFrameLevel") or 1) + 12)
    end

    card.title = helpers.MakeClip(card, EMPTY_TITLE, "GameFontNormal", 12, -10, nil, nil, -12)
    helpers.MakeClip(
      card, "|cff94a3b8Broadcast a ride request bounty to Warlocks on your network:|r",
      "GameFontDisableSmall", 12, -28, nil, nil, -12
    )
    helpers.MakeLabel(card, "Dest:", "GameFontHighlightSmall", 12, -52)

    local destBox = helpers.MakeBox(card, 186, 22)
    destBox:SetPoint("TOPLEFT", card, "TOPLEFT", 50, -47)
    destBox:SetText("Orgrimmar")
    QBM.reqDestBox = destBox

    helpers.MakeLabel(card, "Price:", "GameFontHighlightSmall", 246, -52)
    local priceBox = helpers.MakeBox(card, 80, 22)
    priceBox:SetPoint("TOPLEFT", card, "TOPLEFT", 288, -47)
    priceBox:SetText("1g")
    QBM.reqPriceBox = priceBox

    local function submitBounty()
      local dest = OS.Sanitize(destBox:GetText(), 40)
      if dest == "" then
        dest = "Orgrimmar"
      end
      local copper = OS.ParseMoney(OS.Sanitize(priceBox:GetText(), 24))
      if copper <= 0 then
        copper = 10000
      end
      if destBox.ClearFocus then
        pcall(destBox.ClearFocus, destBox)
      end
      if priceBox.ClearFocus then
        pcall(priceBox.ClearFocus, priceBox)
      end
      if OS.Rider and OS.Rider.RequestRideBounty then
        local ok, err = OS.Rider.RequestRideBounty(dest, copper)
        if not ok and err then
          OS.Print("Request a Ride failed: " .. OS.Str(err, "invalid"))
        end
      end
      refreshRide(true)
    end

    local function onEnterPressed(box)
      if box.ClearFocus then
        box:ClearFocus()
      end
      submitBounty()
    end

    destBox:SetScript("OnEnterPressed", onEnterPressed)
    priceBox:SetScript("OnEnterPressed", onEnterPressed)

    -- Keep "primary" (not "gold"); gold styling is exclusively for Quick Ride booking buttons.
    QBM.reqSubmitBtn = helpers.MakeBtn(
      card, "Request a Ride", 156, 24, submitBounty, "primary",
      "Request a Ride", "Broadcast a ride bounty so nearby Warlocks can offer a summon."
    )
    QBM.reqSubmitBtn:SetPoint("TOPLEFT", card, "TOPLEFT", 12, -78)

    local refreshBtn = helpers.MakeBtn(
      card, "Refresh", 82, 24, function()
        if OS.AdapterHost and OS.AdapterHost.PingAll then
          OS.AdapterHost.PingAll()
        end
        refreshRide(true)
      end, "default",
      "Refresh Networks", "Ping active networks for drivers (20s cooldown)."
    )
    refreshBtn:SetPoint("LEFT", QBM.reqSubmitBtn, "RIGHT", 8, 0)

    local bountyBar = helpers.MakeCard(card, 356, 32, 12, -110, palette.bannerBg, palette.voidPurpleLight)
    card.cancelBtn = helpers.MakeBtn(
      bountyBar, "Cancel", 60, 20, function()
        if OS.Rider and OS.Rider.CancelRideBounty then
          OS.Rider.CancelRideBounty("cancel")
        end
        refreshRide(true)
      end, "danger",
      "Cancel Request", "Cancel your active ride bounty request."
    )
    card.cancelBtn:SetPoint("RIGHT", bountyBar, "RIGHT", -6, 0)
    card.bountyTxt = helpers.MakeClip(bountyBar, "", "GameFontHighlightSmall", 8, nil, card.cancelBtn, "LEFT", -6)
    bountyBar:Hide()
    card.bountyBar = bountyBar

    QBM.reqCancelBtn = card.cancelBtn
    card:Hide()
    QBM.reqCard = card
  end
end

function QBM.Build(parent)
  if QBM.built or type(CreateFrame) ~= "function" then
    return
  end
  local helpers = OS.MainWindow and OS.MainWindow.Helpers
  local theme = OS.UITheme
  if not helpers or not theme then
    return
  end
  SetShown = helpers.SetShown
  HasFocusSafe = helpers.HasFocusSafe
  QBM.built = true

  buildListView(parent, helpers, theme)
  buildMapView(parent, helpers, theme)
  buildRequestCard(parent, helpers, theme)
end

-- ==== Layout, Visibility & Refresh Renderers ====

function QBM.SetTopOffset(topY)
  local y = OS.Num(topY, -72)
  if QBM._lastTopY == y then
    return
  end
  QBM._lastTopY = y
  local parent = QBM.listWrap and QBM.listWrap.GetParent and QBM.listWrap:GetParent() or nil
  if not parent then
    return
  end
  if QBM.listWrap then
    QBM.listWrap:ClearAllPoints()
    QBM.listWrap:SetPoint("TOPLEFT", parent, "TOPLEFT", 8, y)
  end
  if QBM.mapWrap then
    QBM.mapWrap:ClearAllPoints()
    QBM.mapWrap:SetPoint("TOPLEFT", parent, "TOPLEFT", 8, y)
  end
  if QBM.reqCard then
    QBM.reqCard:ClearAllPoints()
    QBM.reqCard:SetPoint("TOPLEFT", parent, "TOPLEFT", 50, y - 56)
  end
end

function QBM.HideAll()
  QBM.hovering, QBM.dirty = false, false
  QBM.CloseClusterPicker()
  if QBM._stopMapDrag then
    QBM._stopMapDrag()
  end
  QBM.mapZoom, QBM.panX, QBM.panY = 1, 0, 0
  if QBM.tileHost then
    updateViewport()
  end
  if QBM.listWrap then
    QBM.listWrap:Hide()
  end
  if QBM.listScroll then
    QBM.listScroll:Hide()
  end
  if QBM.mapWrap then
    QBM.mapWrap:Hide()
  end
  if QBM.reqCard then
    QBM.reqCard:Hide()
  end
  if QBM.pins then
    for idx = 1, #QBM.pins do
      clearPinHover(QBM.pins[idx])
    end
  end
end

do
  local filterOpts = {}

  local function refreshListView(locs, meta, selectedKey, inCombat, filterText)
    local palette = Theme.PALETTE
    local mainWindow = OS.MainWindow
    QBM.CloseClusterPicker()
    SetShown(QBM.mapWrap, false)
    SetShown(QBM.listWrap, true)

    local offset = math.min(mainWindow.qbScrollOffset or 0, math.max(0, #locs - MAX_LIST_ROWS))
    mainWindow.qbScrollOffset = offset
    local isEmpty = #locs == 0
    if QBM.colHdrs and QBM._colHdrsShown ~= not isEmpty then
      QBM._colHdrsShown = not isEmpty
      for idx = 1, #QBM.colHdrs do
        SetShown(QBM.colHdrs[idx], not isEmpty)
      end
    end
    if isEmpty then
      showReqCard(filterText)
    else
      SetShown(QBM.reqCard, false)
    end

    local rowWidth = QBM.listScroll and QBM.listScroll:Update(offset, MAX_LIST_ROWS, #locs) and 452 or 464
    for idx = 1, MAX_LIST_ROWS do
      local row = QBM.rows[idx]
      local loc = locs[offset + idx]
      if loc then
        if row._lastW ~= rowWidth then
          row._lastW = rowWidth
          row:SetWidth(rowWidth)
        end
        local dotColor, priceColor = getLocColors(loc)
        local isSelected = loc.key == selectedKey
        local bg = isSelected and palette.cardSelected or palette.cardBg
        local bd = (isSelected or loc.bestIsQr) and dotColor or palette.stoneBorder
        if row._lastBg ~= bg or row._lastBd ~= bd then
          row._lastBg, row._lastBd = bg, bd
          Theme.PaintBackdrop(row, bg, bd)
        end
        if row._lastLoc ~= loc or row._lastCombat ~= inCombat then
          row.loc, row._lastLoc, row._lastCombat = loc, loc, inCombat
          if row._lastDot ~= dotColor then
            row._lastDot = dotColor
            Theme.SetSolid(row.dot, dotColor)
          end
          setTextIfChanged(row.nameTxt, "|cfff8fafc" .. OS.TruncUtf8(loc.name, 22) .. "|r")
          setTextIfChanged(row.availTxt, formatAvailText(loc))
          setTextIfChanged(row.priceTxt, priceColor .. OS.FormatMoney(loc.displayPrice, zeroPriceLabel(loc)) .. "|r")
          applyRowActionBtn(row.actBtn, loc, inCombat, Theme)
        end
        SetShown(row, true)
      else
        row.loc, row._lastLoc = nil, nil
        SetShown(row, false)
      end
    end

    local moreCount = #locs - (offset + MAX_LIST_ROWS)
    local bounty = getRideBounty()
    local footer = isEmpty and ""
      or moreCount > 0 and ("+" .. moreCount .. " more (scroll wheel)")
      or bounty and ("|cffc084fc" .. formatBountySummary(bounty) .. "|r")
      or (meta.totalLocations .. " active locations · " .. meta.qrLocations .. " Quick Ride")
    setTextIfChanged(QBM.footerTxt, footer)
  end

  local function refreshMapPins(clusters, selectedKey, panX, panY)
    local palette = Theme.PALETTE
    local selectedCluster = nil
    for idx = 1, MAX_PINS do
      local pin = QBM.pins[idx]
      local cluster = clusters[idx]
      if cluster then
        local isSelected = false
        for locIdx = 1, #cluster.locations do
          if cluster.locations[locIdx].key == selectedKey then
            isSelected = true
            selectedCluster = cluster
            break
          end
        end
        local px = cluster.x - panX
        local py = cluster.y - panY
        local onScreen = px >= -28 and px <= MAP_W + 28 and py >= -28 and py <= MAP_H + 28
        local sameCluster = pin._lastCluster == cluster
        pin.cluster = cluster

        if not (sameCluster and pin._lastIsSel == isSelected and pin._lastX == px and pin._lastY == py and pin:IsShown() == onScreen) then
          pin._lastCluster, pin._lastIsSel = cluster, isSelected
          local primary = cluster.primary
          local tierColor, priceColor = getLocColors(primary)
          local baseSz = isSelected and 26 or 22
          if pin._baseSz ~= baseSz then
            pin._baseSz = baseSz
            pin:SetSize(baseSz, baseSz)
            local hoverT = pin._hoverT or 0
            local iconSz = (baseSz - 4) * (1 + hoverT * 0.18)
            pin.icon:SetSize(iconSz, iconSz)
            if hoverT > 0 then
              pin.glow:SetSize(baseSz + 14 + hoverT * 14, baseSz + 14 + hoverT * 14)
            end
          end

          local border = isSelected and palette.runeLavender or tierColor
          if pin._lastRingBd ~= border then
            pin._lastRingBd = border
            Theme.PaintBackdrop(pin.ring, PIN_RING_BG, border)
          end
          pin._pbgBorder = border
          if not pin._hoverBdHi and pin._lastPbgBd ~= border then
            pin._lastPbgBd = border
            Theme.PaintBackdrop(pin.pbg, PIN_PILL_BG, border)
          end

          if not sameCluster then
            local shortPrice = formatSilverPrice(primary.displayPrice, zeroPriceLabel(primary))
            local coloredPrice = priceColor .. shortPrice .. "|r"
            if pin._lastPriceTxt ~= coloredPrice then
              pin._lastPriceTxt = coloredPrice
              pin.ptxt:SetText(coloredPrice)
              pin.pbg:SetWidth(math.max(30, math.min(58, #shortPrice * 6 + 12)))
            end
            local count = #cluster.locations
            if pin._lastClusterCount ~= count then
              pin._lastClusterCount = count
              if count > 1 then
                pin.btxt:SetText(tostring(count))
              end
              SetShown(pin.bbg, count > 1)
            end
          end

          if onScreen then
            if pin._lastX ~= px or pin._lastY ~= py then
              if pin._lastX ~= nil and not sameCluster then
                clearPinHover(pin)
              end
              pin._lastX, pin._lastY = px, py
              pin:ClearAllPoints()
              pin:SetPoint("CENTER", QBM.canvas, "TOPLEFT", px, -py)
            end
            SetShown(pin, true)
          elseif pin:IsShown() then
            clearPinHover(pin)
            SetShown(pin, false)
          end
        end
      elseif pin.cluster or pin._lastCluster or pin:IsShown() then
        pin.cluster, pin._lastCluster, pin._lastIsSel, pin._lastX, pin._lastY = nil, nil, nil, nil, nil
        clearPinHover(pin)
        SetShown(pin, false)
      end
    end
    return selectedCluster
  end

  local function refreshClusterPopover(selectedCluster, selectedKey, panX, panY)
    local pop = QBM.clusterPop
    if not (pop and QBM.clusterPopOpen and selectedCluster and #selectedCluster.locations > 1) then
      QBM.CloseClusterPicker()
      return
    end
    local palette = Theme.PALETTE
    local total = #selectedCluster.locations
    local shownRows = math.min(MAX_CLUSTER_ROWS, total)
    local hasMore = total > MAX_CLUSTER_ROWS

    setTextIfChanged(pop.title, "|cffffd100Pick a destination (" .. total .. ")|r")
    for idx = 1, MAX_CLUSTER_ROWS do
      local row = pop.rows[idx]
      local loc = selectedCluster.locations[idx]
      if loc then
        local dotColor, priceColor = getLocColors(loc)
        local isSelected = loc.key == selectedKey
        local bg = isSelected and palette.cardSelected or palette.cardBg
        local bd = (isSelected or loc.bestIsQr) and dotColor or palette.stoneBorder
        if row._lastBg ~= bg or row._lastBd ~= bd then
          row._lastBg, row._lastBd = bg, bd
          Theme.PaintBackdrop(row, bg, bd)
        end
        if row._lastDot ~= dotColor then
          row._lastDot = dotColor
          Theme.SetSolid(row.dot, dotColor)
        end
        row.loc = loc
        setTextIfChanged(row.nameTxt, (isSelected and "|cffffd100" or "|cfff8fafc") .. loc.name .. "|r")
        local priceStr = (loc.bestIsQr and "QR " or "") .. OS.FormatMoney(loc.displayPrice, zeroPriceLabel(loc))
        setTextIfChanged(row.priceTxt, priceColor .. priceStr .. "|r")
        SetShown(row, true)
      else
        row.loc = nil
        SetShown(row, false)
      end
    end

    if hasMore then
      setTextIfChanged(pop.moreBtn.text, "+" .. (total - MAX_CLUSTER_ROWS) .. " more in List")
      pop.moreBtn:ClearAllPoints()
      pop.moreBtn:SetPoint("TOPLEFT", pop, "TOPLEFT", 8, -26 - shownRows * 25)
      SetShown(pop.moreBtn, true)
    else
      SetShown(pop.moreBtn, false)
    end

    local popH = 28 + shownRows * 25 + (hasMore and 21 or 4)
    if pop._lastH ~= popH then
      pop._lastH = popH
      pop:SetHeight(popH)
    end
    local anchorX = selectedCluster.x - panX
    local anchorY = selectedCluster.y - panY
    local popX = anchorX > MAP_W * 0.5 and (anchorX - 264) or (anchorX + 18)
    popX = clamp(popX, 6, math.max(6, MAP_W - 254))
    local popY = clamp(anchorY - 16, 28, math.max(28, MAP_H - popH - 6))
    if pop._lastX ~= popX or pop._lastY ~= popY then
      pop._lastX, pop._lastY = popX, popY
      pop:ClearAllPoints()
      pop:SetPoint("TOPLEFT", QBM.canvas, "TOPLEFT", popX, -popY)
    end
    SetShown(pop, true)
  end

  local function refreshMapStrip(locs, selectedLoc, inCombat)
    local strip = QBM.strip
    if selectedLoc then
      setTextIfChanged(strip.line1, selectedLoc.name .. " · " .. OS.FormatMoney(selectedLoc.displayPrice, zeroPriceLabel(selectedLoc)))
      local line2 = selectedLoc.bestIsQr
        and ("|cfffbbf24Quick Ride · " .. selectedLoc.qrCount .. " open|r")
        or ("|cff38bdf8"
          .. (selectedLoc.canBookNormal
            and (selectedLoc.qrAvailable and "Cheapest · normal list" or "Normal list")
            or "Unavailable for instant book")
          .. "|r")
      setTextIfChanged(strip.line2, line2)
    else
      local bounty = getRideBounty()
      setTextIfChanged(strip.line1, #locs > 0 and "Click a hub pin to select" or "No active locations yet")
      setTextIfChanged(
        strip.line2,
        bounty and ("|cffc084fc" .. formatBountySummary(bounty) .. "|r")
          or (#locs > 0 and "" or "Use Request a Ride above")
      )
    end
    strip.drvBtn.loc = selectedLoc
    if selectedLoc then
      applyRowActionBtn(strip.actBtn, selectedLoc, inCombat, Theme)
      SetShown(strip.drvBtn, true)
    else
      strip.actBtn.loc = nil
      applyActionBtn(strip.actBtn, "Select pin", "subtle", false, Theme)
      SetShown(strip.drvBtn, false)
    end
  end

  local function refreshMapView(locs, clusters, unmapped, selectedLoc, selectedKey, inCombat, filterText)
    SetShown(QBM.listWrap, false)
    SetShown(QBM.mapWrap, true)
    if not QBM.officialMapLoaded and not QBM.officialMapAttempted then
      QBM.officialMapAttempted = true
      QBM.LoadOfficialMap()
    end
    updateViewport()
    if #locs == 0 then
      showReqCard(filterText)
    else
      SetShown(QBM.reqCard, false)
    end

    local panX = QBM.panX or 0
    local panY = QBM.panY or 0
    local selectedCluster = refreshMapPins(clusters, selectedKey, panX, panY)

    local unmappedCount = #unmapped
    if QBM._lastUnmappedCount ~= unmappedCount then
      QBM._lastUnmappedCount = unmappedCount
      if unmappedCount > 0 then
        setTextIfChanged(QBM.unmappedBtn.text, "+" .. unmappedCount .. " other")
      end
      SetShown(QBM.unmappedBtn, unmappedCount > 0)
    end

    refreshClusterPopover(selectedCluster, selectedKey, panX, panY)
    refreshMapStrip(locs, selectedLoc, inCombat)
  end

  function QBM.Refresh(mode, filterText, force)
    if not QBM.built then
      return nil, nil
    end
    if mode ~= "qb_list" and mode ~= "qb_map" then
      QBM.HideAll()
      return nil, nil
    end

    local listWrap = QBM.listWrap
    if QBM.hovering and listWrap and type(listWrap.IsMouseOver) == "function" and not listWrap:IsMouseOver() then
      QBM.hovering = false
    end
    -- Defer background list refreshes while hovering so rows do not shift under the cursor.
    if not force
      and mode == "qb_list"
      and listWrap
      and listWrap:IsShown()
      and QBM.hovering
      and not (QBM.reqCard and QBM.reqCard:IsShown())
    then
      QBM.dirty = true
      return QBM.lastLoc, QBM.lastMeta
    end
    if force then
      QBM.dirty = false
    end

    local mainWindow = OS.MainWindow
    local getDriversVer = OS.AdapterHost and OS.AdapterHost.GetDriversVersion
    local ver = type(getDriversVer) == "function" and getDriversVer() or nil
    local filterKey = filterText or ""
    local zoom = clamp(QBM.mapZoom or 1, MIN_ZOOM, MAX_ZOOM)
    local zoomKey = mode == "qb_map" and math.floor(zoom * 100 + 0.5) or 100
    local now = type(OS.Epoch) == "function" and OS.Epoch() or 0
    local hour = type(OS.CurrentHour) == "function" and OS.CurrentHour() or 0
    local faction = type(OS.PlayerFaction) == "function" and OS.PlayerFaction() or ""
    local selfKey = type(OS.Key) == "function" and type(OS.PlayerName) == "function"
      and OS.Key(OS.PlayerName()) or ""

    local cache = QBM._cache
    local locs, meta, clusters, unmapped
    if ver ~= nil and cache
      and cache.ver == ver
      and cache.filter == filterKey
      and cache.hour == hour
      and cache.faction == faction
      and cache.selfKey == selfKey
      and (not cache.nextCdExp or now < cache.nextCdExp)
    then
      locs, meta = cache.locs, cache.meta
    else
      filterOpts.filter = filterText
      locs, meta = OS.Rider.GetQuickBookLocations(filterOpts)
      local nextCdExp = nil
      local freeCooldown = OS.db and OS.db.rider and OS.db.rider.freeCooldown
      if type(freeCooldown) == "table" then
        for _, exp in pairs(freeCooldown) do
          if type(exp) == "number" and exp > now and (not nextCdExp or exp < nextCdExp) then
            nextCdExp = exp
          end
        end
      end
      local postVer = type(getDriversVer) == "function" and getDriversVer() or nil
      cache = postVer ~= nil and {
        ver = postVer,
        filter = filterKey,
        hour = hour,
        faction = faction,
        selfKey = selfKey,
        nextCdExp = nextCdExp,
        locs = locs,
        meta = meta,
      } or nil
      QBM._cache = cache
    end

    if mode == "qb_map" then
      if cache and cache.zoomKey == zoomKey and cache.clusters then
        clusters, unmapped = cache.clusters, cache.unmapped
      else
        local pxMap = cache and cache.px
        local pyMap = cache and cache.py
        if not pxMap then
          pxMap, pyMap = {}, {}
          for idx = 1, #locs do
            local loc = locs[idx]
            if type(loc.drivers) == "table" then
              for dIdx = 1, #loc.drivers do
                local drv = loc.drivers[dIdx]
                if drv and drv.mapID and drv.mapID > 0
                  and drv.x and drv.y and (drv.x ~= 0 or drv.y ~= 0)
                then
                  local ax, ay = QBM.ProjectToCroppedAzeroth(drv.mapID, drv.x, drv.y)
                  if ax and ay then
                    pxMap[loc], pyMap[loc] = ax, ay
                    break
                  end
                end
              end
            end
          end
          if cache then
            cache.px, cache.py = pxMap, pyMap
          end
        end
        clusters, unmapped = QBM.ComputeClusters(locs, MAP_W * zoom, MAP_H * zoom, pxMap, pyMap)
        if cache then
          cache.zoomKey, cache.clusters, cache.unmapped = zoomKey, clusters, unmapped
        end
      end
      QBM._lastClusters = clusters
    end

    QBM.lastMeta = meta
    local selectedKey = mainWindow.selectedLocationKey
    local selectedLoc = nil
    for idx = 1, #locs do
      if locs[idx].key == selectedKey then
        selectedLoc = locs[idx]
        break
      end
    end
    if not selectedLoc and selectedKey then
      mainWindow.selectedLocationKey = nil
    end
    QBM.lastLoc = selectedLoc

    local inCombat = OS.InCombat()
    if mode == "qb_list" then
      refreshListView(locs, meta, selectedKey, inCombat, filterText)
    elseif mode == "qb_map" then
      refreshMapView(locs, clusters, unmapped, selectedLoc, selectedKey, inCombat, filterText)
    end
    return selectedLoc, meta
  end
end
