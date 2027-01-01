local _, OS = ...

-- ==== Module Header, Imports & Shared Constants ====
-- Draws summon-spot pins on the world map, one pooled pin per driver cluster,
-- plus a single popover for booking and a single on/off toggle button.
-- Frames are created lazily and never during combat lockdown.

local UITheme = OS.UITheme

local WMP = { pins = {} }
OS.WorldMapPins = WMP

local floor, min, max = math.floor, math.min, math.max
local Num, OptNum, Str, IsSecret, FormatMoney = OS.Num, OS.OptNum, OS.Str, OS.IsSecret, OS.FormatMoney

-- Hard cap shared by clustering and the pin pool (OpenSummonMapPin1..64).
local MAX_PINS = 64

-- Spots above this map height hang their pin below the anchor instead of above it.
local FLIP_Y = 0.14

-- Forward declaration: assigned in the pin block, used by the popover and refresh blocks.
local ComputeOffer

-- ==== Shared Helpers, Combat Lockdown & Strata Guards ====

local function IsFunc(v)
  return type(v) == "function"
end

-- Saved value may be a secret or a stale casing; only the three known modes pass.
local function GetMapIconSize()
  local raw = OS.db and OS.db.ui and OS.db.ui.mapIconSize
  if not IsSecret(raw) and (raw == "small" or raw == "logo" or raw == "large") then
    return raw
  end
  raw = Str(raw, ""):lower()
  return (raw == "small" or raw == "logo") and raw or "large"
end

-- Pins default to on; only an explicit false turns them off.
local function IsPinsEnabled()
  return not (OS.db and OS.db.ui and OS.db.ui.showMapPins == false)
end

local function CreatePinTex(parent, layer, sublevel, texture, size, relPoint, yOff)
  local tex = parent:CreateTexture(nil, layer, nil, sublevel)
  tex:SetTexture(texture)
  tex:SetSize(size, size)
  tex:SetPoint("CENTER", parent, relPoint or "CENTER", 0, yOff or 0)
  return tex
end

-- Frame-tree changes are blocked in combat; remember to retry on PLAYER_REGEN_ENABLED.
local function CheckCombatLockdown()
  if OS.InCombat() then
    WMP._pendCombat = true
    return true
  end
end

-- Returns nil when already parented, false when blocked, true after a reparent.
local function EnsureParent(frame, parent, level)
  if parent and IsFunc(frame.GetParent) and IsFunc(frame.SetParent) and frame:GetParent() ~= parent then
    if CheckCombatLockdown() or not pcall(frame.SetParent, frame, parent) then
      return false
    end
    frame._st = nil
    if level and IsFunc(frame.SetFrameLevel) then
      frame:SetFrameLevel(level)
    end
    return true
  end
end

-- Follow the map's strata so pins stay visible when the map is maximized.
local function ResolveMapStrata(mapFrame, isPopover)
  local ok, strata = pcall(mapFrame and mapFrame.GetFrameStrata, mapFrame)
  local full, fullDialog, dialog = "FULLSCREEN", "FULLSCREEN_DIALOG", "DIALOG"
  strata = ok and not IsSecret(strata) and strata
  local isFull = strata == full or strata == fullDialog
  return isPopover and (isFull and fullDialog or dialog) or ((isFull or strata == dialog) and strata or "HIGH")
end

local function SetStrataSafe(frame, strata)
  if frame and frame._st ~= strata and IsFunc(frame.SetFrameStrata) and not CheckCombatLockdown()
    and pcall(frame.SetFrameStrata, frame, strata) then
    frame._st = strata
  end
end

local function UpdatePriceBgWidth(pin, mode, len)
  local isLarge = mode == "large"
  local width = max(isLarge and 36 or 32, min(isLarge and 68 or 64, len * 6 + (isLarge and 14 or 12)))
  if pin._lastPw ~= width then
    pin._lastPw = width
    pin.priceBg:SetWidth(width)
  end
end

local function FiniteNum(v)
  return type(v) == "number" and OptNum(v) or nil
end

local function SafeFrameLevel(frame)
  if not frame or not IsFunc(frame.GetFrameLevel) then
    return 1
  end
  local ok, level = pcall(frame.GetFrameLevel, frame)
  return ok and Num(level, 1) or 1
end

local function HasFreeSeat(drv)
  return drv.seats == nil or Num(drv.seats, 1) > 0
end

-- Only a stitched OpenMap install supplies its own projection API.
local function GetOpenMapAPI()
  local api = _G.OpenMapAPI
  if type(api) ~= "table" or not IsFunc(api.IsStitched) then
    return nil
  end
  local ok, stitched = pcall(api.IsStitched)
  return (ok and not IsSecret(stitched) and stitched == true) and api or nil
end

-- ==== Coordinate Projection & Pin Clustering (Block 1) ====

local OpenMapViewSig, OpenMapPinSig, GridStep

do
  local abs = math.abs

  -- Visible { width, height } per icon mode: teardrop plus price tag. A price tag may
  -- touch the thin tip of the pin above it.
  local PIN_FOOTPRINT = {
    large = { 40, 56 },
    small = { 34, 42 },
    logo = { 34, 45 },
  }
  local DEFAULT_GAP = 0.025
  local ZOOM_STEP = 0.07

  -- Both caches are capped at 512 entries and reset wholesale when full.
  local mapPosCache, mapPosCount = {}, 0
  local openWorldCache, openWorldCount = {}, 0
  local cachedOpenMapApi, cachedWorldFromMap

  local function CacheMapPos(dstMap, srcMap, key, value)
    if mapPosCount >= 512 then
      mapPosCache, mapPosCount = {}, 0
    end
    local bySrc = mapPosCache[dstMap]
    if not bySrc then
      bySrc = {}
      mapPosCache[dstMap] = bySrc
    end
    local byKey = bySrc[srcMap]
    if not byKey then
      byKey = {}
      bySrc[srcMap] = byKey
    end
    byKey[key], mapPosCount = value, mapPosCount + 1
  end

  -- Cached OpenMap map-to-world lookup; a false entry remembers a failed lookup.
  local function OpenMapWorldFromMap(api, mapID, x, y)
    if not IsFunc(api.WorldFromMap) then
      return nil, nil
    end
    if cachedOpenMapApi ~= api or cachedWorldFromMap ~= api.WorldFromMap then
      openWorldCache, openWorldCount, cachedOpenMapApi, cachedWorldFromMap = {}, 0, api, api.WorldFromMap
    end
    local key = (mapID * 1001 + floor(x * 1000 + 0.5)) * 1001 + floor(y * 1000 + 0.5)
    local hit = openWorldCache[key]
    if hit ~= nil then
      return hit and hit[1] or nil, hit and hit[2] or nil
    end
    local ok, wx, wy = pcall(api.WorldFromMap, mapID, x, y)
    if not ok or IsSecret(wx) or IsSecret(wy) then
      return nil, nil
    end
    wx, wy = FiniteNum(wx), FiniteNum(wy)
    if openWorldCount >= 512 then
      openWorldCache, openWorldCount = {}, 0
    end
    openWorldCount = openWorldCount + 1
    if wx and wy then
      openWorldCache[key] = { wx, wy }
      return wx, wy
    end
    openWorldCache[key] = false
    return nil, nil
  end

  -- Projects a point through OpenMap and rounds it to 1/10000 for cache signatures.
  local function QuantizedOpenMapPos(api, mapID, x, y, targetMap)
    local wx, wy = OpenMapWorldFromMap(api, mapID, x, y)
    if wx == nil then
      wx, wy = x, y
    end
    local ok, mx, my = pcall(api.MapFromWorld, targetMap or mapID, wx, wy)
    if ok then
      mx, my = FiniteNum(mx), FiniteNum(my)
      if mx and my then
        return floor(mx * 10000 + 0.5), floor(my * 10000 + 0.5)
      end
    end
    return nil, nil
  end

  -- Signature of the current OpenMap view, so a pan or zoom invalidates cached clusters.
  OpenMapViewSig = function(api, mapID)
    if not IsFunc(api.MapFromWorld) then
      return nil
    end
    local x1, y1 = QuantizedOpenMapPos(api, mapID, 0.25, 0.25, mapID)
    if x1 == nil then
      return nil
    end
    local x2, y2 = QuantizedOpenMapPos(api, mapID, 0.75, 0.75, mapID)
    if x2 == nil then
      return nil
    end
    return "1:" .. x1 .. "," .. y1 .. "," .. x2 .. "," .. y2
  end

  -- Fallback signature built from the first projected driver position.
  OpenMapPinSig = function(api, mapID, clusters)
    local drv = clusters[1] and clusters[1].drivers and clusters[1].drivers[1]
    if not drv then
      return nil
    end
    local px, py = QuantizedOpenMapPos(api, floor(Num(drv.mapID, 0)), Num(drv.x, 0), Num(drv.y, 0), mapID)
    return px and ("1:p" .. px .. "," .. py) or nil
  end

  -- Projects a driver position from its own map onto the shown map.
  -- Returns nil, nil when the point is invalid, off-map, or cannot be converted.
  local function ProjectCoords(srcMap, x, y, dstMap, openApi)
    if srcMap <= 0 then
      return nil, nil
    end
    x, y = FiniteNum(x), FiniteNum(y)
    if not x or not y or x < 0 or x > 1 or y < 0 or y > 1 or (x == 0 and y == 0) then
      return nil, nil
    end
    -- Stitched OpenMap maps use their own projection and allow a small overscan.
    if openApi and IsFunc(openApi.WorldFromMap) and IsFunc(openApi.MapFromWorld) then
      local wx, wy = OpenMapWorldFromMap(openApi, srcMap, x, y)
      if wx ~= nil then
        local ok, mx, my = pcall(openApi.MapFromWorld, dstMap, wx, wy)
        mx, my = ok and FiniteNum(mx) or nil, ok and FiniteNum(my) or nil
        if mx and my and mx >= -0.05 and mx <= 1.05 and my >= -0.05 and my <= 1.05 and not (mx == 0 and my == 0) then
          return mx, my
        end
      end
      return nil, nil
    end
    if srcMap == dstMap then
      return x, y
    end
    local key = floor(x * 1000 + 0.5) * 1001 + floor(y * 1000 + 0.5)
    local bySrc = mapPosCache[dstMap]
    local byKey = bySrc and bySrc[srcMap]
    local hit = byKey and byKey[key]
    if hit ~= nil then
      return hit and hit[1] or nil, hit and hit[2] or nil
    end
    if type(C_Map) ~= "table" or not IsFunc(C_Map.GetWorldPosFromMapPos) or not IsFunc(C_Map.GetMapPosFromWorldPos) then
      return nil, nil
    end
    local ok, continentID, worldPos = pcall(C_Map.GetWorldPosFromMapPos, srcMap, UITheme.Vec2(x, y))
    if not ok or IsSecret(continentID) or IsSecret(worldPos) then
      return nil, nil
    end
    if not continentID or not worldPos then
      CacheMapPos(dstMap, srcMap, key, false)
      return nil, nil
    end
    local ok2, _, mapPos = pcall(C_Map.GetMapPosFromWorldPos, continentID, worldPos, dstMap)
    if not ok2 or IsSecret(mapPos) then
      return nil, nil
    end
    if type(mapPos) ~= "table" or not IsFunc(mapPos.GetXY) then
      CacheMapPos(dstMap, srcMap, key, false)
      return nil, nil
    end
    local ok3, mx, my = pcall(mapPos.GetXY, mapPos)
    if not ok3 or IsSecret(mx) or IsSecret(my) then
      return nil, nil
    end
    mx, my = FiniteNum(mx), FiniteNum(my)
    if not mx or not my or mx < 0 or mx > 1 or my < 0 or my > 1 or (mx == 0 and my == 0) then
      CacheMapPos(dstMap, srcMap, key, false)
      return nil, nil
    end
    CacheMapPos(dstMap, srcMap, key, { mx, my })
    return mx, my
  end

  -- Pin footprint as a fraction of the map, plus a signature that changes when pins must be
  -- regrouped. Rounded to ~7% zoom steps so clusters stay stable while the zoom animates.
  GridStep = function(mapW, mapH, scale, mode)
    local size = PIN_FOOTPRINT[mode] or PIN_FOOTPRINT.large
    local step = floor(math.log(scale / mapW) / ZOOM_STEP + 0.5)
    local unit = math.exp(step * ZOOM_STEP)
    return size[1] * unit, size[2] * unit * mapW / mapH, step .. ":" .. mode .. ":" .. floor(mapW / mapH * 100 + 0.5)
  end

  -- Index and squared distance (in pin footprints) of the nearest of entries[1..last] whose
  -- pin overlaps entry's pin; nil when none does.
  local function NearestOverlap(entries, last, entry, gapX, gapY)
    local best, bestDist
    for i = 1, last do
      local other = entries[i]
      local dx, dy = abs(other.x - entry.x) / gapX, abs(other.y - entry.y) / gapY
      -- A flipped and an unflipped pin point away from each other, so the pair needs twice the height.
      if dx < 1 and dy < ((other.y < FLIP_Y) ~= (entry.y < FLIP_Y) and 2 or 1) then
        local dist = dx * dx + dy * dy
        if not bestDist or dist < bestDist then
          best, bestDist = i, dist
        end
      end
    end
    return best, bestDist
  end

  -- Moves b's points into a and re-centers a on the centroid.
  local function MergeInto(a, b)
    local n, m = #a._pts, #b._pts
    a.x, a.y = (a.x * n + b.x * m) / (n + m), (a.y * n + b.y * m) / (n + m)
    for i = 1, m do
      a._pts[n + i] = b._pts[i]
    end
  end

  -- Joins each entry to its nearest overlapping predecessor.
  local function Sweep(entries, gapX, gapY)
    local out = {}
    for i = 1, #entries do
      local entry = entries[i]
      local best = NearestOverlap(out, #out, entry, gapX, gapY)
      if best then
        MergeInto(out[best], entry)
      else
        out[#out + 1] = entry
      end
    end
    return out
  end

  local function ByIndex(a, b)
    return a.i < b.i
  end

  local function ByFirstPoint(a, b)
    return a._pts[1].i < b._pts[1].i
  end

  local function ByPosition(a, b)
    if a.x ~= b.x then
      return a.x < b.x
    end
    if a.y ~= b.y then
      return a.y < b.y
    end
    return a.i < b.i
  end

  -- Groups points whose pins would overlap. The result does not depend on driver order;
  -- drivers keep their fair-sort order inside a cluster.
  local function ClusterPoints(points, gapX, gapY)
    table.sort(points, ByPosition)
    local clusters = {}
    for i = 1, #points do
      local point = points[i]
      clusters[i] = {
        x = point.x, y = point.y, _pts = { point },
        dest = "", hasQuickRide = false, drivers = {},
      }
    end
    -- Cheap pre-pass for near-identical spots, coarser only for very crowded maps.
    clusters = Sweep(clusters, gapX * 0.25, gapY * 0.25)
    if #clusters > 80 then
      clusters = Sweep(clusters, gapX * 0.5, gapY * 0.5)
    end
    -- Closest pair first: any other order lets a moving centroid swallow its neighbours.
    while true do
      local bestA, bestB, bestDist
      for b = 2, #clusters do
        local a, dist = NearestOverlap(clusters, b - 1, clusters[b], gapX, gapY)
        if a and (not bestDist or dist < bestDist) then
          bestA, bestB, bestDist = a, b, dist
        end
      end
      if not bestA then
        break
      end
      MergeInto(clusters[bestA], clusters[bestB])
      table.remove(clusters, bestB)
    end
    for i = 1, #clusters do
      table.sort(clusters[i]._pts, ByIndex)
    end
    table.sort(clusters, ByFirstPoint)
    for i = #clusters, MAX_PINS + 1, -1 do
      clusters[i] = nil
    end
    return clusters
  end

  -- Groups every known driver into clusters whose pins would overlap on the target map.
  -- gapX/gapY are the pin footprint in map units (see GridStep).
  -- Passing false as the API disables OpenMap; passing nil looks it up.
  function WMP.ComputePins(targetMapID, openApiArg, gapX, gapY)
    local mapID = floor(Num(targetMapID, 0))
    if mapID <= 0 or not OS.AdapterHost or not OS.AdapterHost.GetDrivers then
      return {}
    end
    OS.EnsureDB()
    if not IsPinsEnabled() then
      return {}
    end
    local openApi = (openApiArg == nil) and GetOpenMapAPI() or (openApiArg or nil)
    local drivers = OS.AdapterHost.GetDrivers("", false)
    local points = {}
    for i = 1, #drivers do
      local drv = drivers[i]
      local px, py = ProjectCoords(floor(Num(drv.mapID, 0)), Num(drv.x, 0), Num(drv.y, 0), mapID, openApi)
      if px and py then
        points[#points + 1] = { x = px, y = py, i = i, drv = drv }
      end
    end
    local clusters = ClusterPoints(points, Num(gapX, DEFAULT_GAP), Num(gapY, DEFAULT_GAP))
    for c = 1, #clusters do
      local cluster = clusters[c]
      local hasStructured, structOpen, chatOpen = false, false, false
      local structMin, chatMin, anyMin = 0, 0, 0
      for i = 1, #cluster._pts do
        local drv = cluster._pts[i].drv
        cluster.drivers[i] = drv
        local isOpen, price = (drv.state == "open" and HasFreeSeat(drv)), floor(Num(drv.price, 0))
        if price > 0 and (anyMin == 0 or price < anyMin) then
          anyMin = price
        end
        -- Structured (addon) drivers outrank chat-only sightings for price and open state.
        if not drv.readOnly then
          hasStructured = true
          if isOpen then
            structOpen = true
            if price > 0 and (structMin == 0 or price < structMin) then
              structMin = price
            end
            if drv.quickRide == true and Num(drv.queue, 0) == 0 then
              cluster.hasQuickRide = true
            end
          end
        elseif isOpen then
          chatOpen = true
          if price > 0 and (chatMin == 0 or price < chatMin) then
            chatMin = price
          end
        end
        if cluster.dest == "" then
          cluster.dest = Str(drv.dest, "")
          cluster.destKey = (drv.destKey and drv.destKey ~= "") and drv.destKey or select(2, OS.Places.Normalize(cluster.dest))
        end
      end
      if not hasStructured then
        structOpen, structMin = chatOpen, chatMin
      end
      cluster.count, cluster.hasOpen = #cluster.drivers, structOpen
      cluster.minPrice, cluster._pts = structMin > 0 and structMin or anyMin, nil
    end
    return clusters
  end
end

-- ==== Pin Pool, Hover Animation & Offer Selection (Block 2) ====

local TintPin, ResetPinHover, ApplyPinModeAndFlip, GetOrCreatePin, BuildQrByDest

do
  local EMPTY_DRIVERS = {}

  -- { pinW, pinH, dropSize, iconSize, glowSize, offsetY, priceBgH }; dropSize 0 = ring-only logo.
  local PIN_MODES = {
    large = { 40, 54, 54, 26, 44, 18, 15 },
    small = { 30, 40, 40, 20, 32, 13, 14 },
    logo = { 30, 30, 0, 24, 40, 0, 14 },
  }

  -- Bridge adapters that advertise a zero price are genuinely free rides.
  local function IsFreeAdapter(drv)
    return drv and (drv.adapterId == "sumunion" or drv.adapterId == "wyft") and floor(Num(drv.price, 0)) == 0
  end

  local function IsQuickRideEligible(drv)
    return drv.quickRide == true and not drv.readOnly and drv.state == "open" and HasFreeSeat(drv) and Num(drv.queue, 0) == 0
  end

  -- Colors the pin by offer type (gold Quick Ride, blue MageSS-only, purple open, grey idle);
  -- t is the 0..1 hover ramp.
  TintPin = function(pin, t)
    local cluster, offer = pin.cluster, pin._offer
    local isQuick
    if offer ~= nil then
      isQuick = offer.isQuick
    else
      isQuick = cluster and cluster.hasQuickRide
    end
    local onlyMage = offer ~= nil and offer.onlyMage
    local r, g, b
    if isQuick then
      r, g, b = 0.984 + t * 0.016, 0.749 + t * 0.151, 0.141 + t * 0.279
    elseif onlyMage then
      r, g, b = 0.22 + t * 0.18, 0.68 + t * 0.2, 0.96 + t * 0.04
    elseif cluster and cluster.hasOpen then
      r, g, b = 0.58 + t * 0.2, 0.3 + t * 0.24, 0.94 + t * 0.06
    else
      r, g, b = 0.46 + t * 0.22, 0.46 + t * 0.22, 0.54 + t * 0.24
    end
    if pin.drop and pin.drop.SetVertexColor then
      pin.drop:SetVertexColor(r, g, b, 1)
    end
    if pin.ring and pin.ring.SetVertexColor then
      pin.ring:SetVertexColor(r, g, b, 1)
    end
    if pin.glow and pin.glow.SetVertexColor then
      if isQuick then
        pin.glow:SetVertexColor(0.984, 0.749, 0.141, 0.22 + t * 0.56)
      elseif onlyMage then
        pin.glow:SetVertexColor(0.22, 0.74, 0.98, 0.18 + t * 0.56)
      elseif cluster and cluster.hasOpen then
        pin.glow:SetVertexColor(0.76, 0.44, 1, 0.14 + t * 0.56)
      else
        pin.glow:SetVertexColor(0.58, 0.56, 0.72, 0.08 + t * 0.36)
      end
    end
    if pin.icon and pin.icon.SetVertexColor then
      if cluster and cluster.hasOpen then
        pin.icon:SetVertexColor(1, 1, 1, 1)
      else
        local grey = 0.62 + t * 0.25
        pin.icon:SetVertexColor(grey, grey, grey + 0.06, 1)
      end
    end
    local pill = pin.priceBg
    if isQuick then
      UITheme.SetBorderColor(pill, 0.984, 0.749, 0.141)
    elseif onlyMage then
      UITheme.SetBorderColor(pill, 0.22, 0.74, 0.98)
    elseif t > 0.05 then
      UITheme.SetBorderColor(pill, 1, 0.86, 0.35)
    else
      UITheme.SetBorderColor(pill, 0.95, 0.78, 0.25, 0.95)
    end
    pin._hoverLevel = t
  end

  -- Ramps the hover level over 0.12s, then detaches itself.
  local function OnPinUpdate(pin, elapsed)
    local step = ((type(elapsed) == "number" and elapsed > 0 and elapsed < 0.25) and elapsed or 0.016) / 0.12
    if pin._hoverGoal > pin._hoverT then
      pin._hoverT = min(1, pin._hoverT + step)
    elseif pin._hoverGoal < pin._hoverT then
      pin._hoverT = max(0, pin._hoverT - step)
    end
    TintPin(pin, pin._hoverT)
    if pin._hoverT == pin._hoverGoal then
      pin:SetScript("OnUpdate", nil)
    end
  end

  local function OnPinClick(pin)
    if pin.cluster then
      WMP.ShowPopover(pin)
    end
  end

  -- Tooltip lists up to 6 drivers; the Free label mirrors the rider's own free-ride cooldown.
  local function OnPinEnter(pin)
    pin._hoverGoal = 1
    if pin.SetScript then
      pin:SetScript("OnUpdate", OnPinUpdate)
    end
    local cluster, tip = pin.cluster, _G.GameTooltip
    if not cluster or not tip then
      return
    end
    local offer = pin._offer or ComputeOffer(cluster)
    local title = (offer and offer.dest ~= "" and offer.dest) or (cluster.dest ~= "" and cluster.dest) or "Summon Spot"
    tip:SetOwner(pin, "ANCHOR_TOP")
    tip:AddLine(title .. " (" .. cluster.count .. ")", 0.753, 0.518, 0.988)
    if offer and offer.isQuick then
      tip:AddLine("Quick Ride · " .. FormatMoney(offer.price, "Free"), 0.984, 0.749, 0.141)
    end
    if offer and offer.mageDriver ~= nil then
      tip:AddLine("MageSS · " .. (offer.magePrice == 0 and "FREE" or FormatMoney(offer.magePrice)), 0.36, 0.78, 1)
    end
    local now = OS.Epoch()
    local freeCd = OS.db and OS.db.rider and OS.db.rider.freeCooldown
    local myKey = OS.Key(OS.PlayerName())
    for i = 1, min(6, #cluster.drivers) do
      local drv = cluster.drivers[i]
      local seatsTxt = (drv.seats ~= nil and not IsSecret(drv.seats)) and (" · " .. tostring(drv.seats) .. " seats") or ""
      local drvDest = Str(drv.dest, "")
      local destTxt = drvDest ~= "" and (" · " .. drvDest) or ""
      local mageOnly = (drv.warlockOpen == false)
      local cdUntil = (freeCd and (freeCd[drv.key] or (OS.AltRealmlessKey and freeCd[OS.AltRealmlessKey(drv.key)]))) or 0
      local freeLabel = (not mageOnly and (IsFreeAdapter(drv) or (IsQuickRideEligible(drv) and (myKey == "" or drv.key ~= myKey) and cdUntil <= now))) and "Free" or nil
      local magePrice = (mageOnly and drv.mageScroll == true) and max(0, floor(Num(drv.magePrice, 0))) or nil
      local priceTxt = mageOnly and (magePrice ~= nil and (magePrice == 0 and "FREE" or FormatMoney(magePrice)) or "Mage") or FormatMoney(drv.price, freeLabel)
      local tag = drv.readOnly and " [Chat]" or ((mageOnly and drv.mageScroll == true) and " [MageSS]" or "")
      tip:AddLine(Str(drv.name, "?") .. destTxt .. " · " .. priceTxt .. " · " .. Str(drv.state, "?") .. seatsTxt .. tag, 0.9, 0.92, 0.98)
    end
    if #cluster.drivers > 6 then
      tip:AddLine("+" .. (#cluster.drivers - 6) .. " more", 0.65, 0.7, 0.8)
    end
    tip:AddLine("Click to request summon or browse", 0.659, 0.333, 0.969)
    tip:Show()
  end

  local function OnPinLeave(pin)
    pin._hoverGoal = 0
    if pin.SetScript then
      pin:SetScript("OnUpdate", OnPinUpdate)
    end
    if _G.GameTooltip then
      _G.GameTooltip:Hide()
    end
  end

  -- Snaps the pin back to its resting tint; also used as the OnHide script.
  ResetPinHover = function(pin)
    pin._lastGlowMode = nil
    UITheme.OwnedTip(pin)
    if pin._hoverGoal ~= 0 or pin._hoverT ~= 0 or pin._hoverLevel ~= 0 then
      pin._hoverGoal, pin._hoverT = 0, 0
      if pin.SetScript then
        pin:SetScript("OnUpdate", nil)
      end
      TintPin(pin, 0)
    end
  end

  -- Resizes for the icon mode, and flips the drop below its anchor for spots near the top edge.
  ApplyPinModeAndFlip = function(pin, flip, mode)
    local spec = PIN_MODES[mode] or PIN_MODES.large
    if pin._md ~= mode then
      pin._md, pin._lastFlip, pin._lastGlowMode = mode, nil, nil
      pin:SetSize(spec[1], spec[2])
      pin.icon:SetSize(spec[4], spec[4])
      pin.glow:SetSize(spec[5], spec[5])
      pin.priceBg:SetHeight(spec[7])
      if spec[3] > 0 then
        pin.drop:SetSize(spec[3], spec[3])
        pin.drop:Show()
        pin.ring:Hide()
      else
        pin.drop:Hide()
        pin.ring:SetSize(spec[1], spec[1])
        pin.ring:Show()
      end
      if pin._ll then
        UpdatePriceBgWidth(pin, mode, pin._ll)
      end
      TintPin(pin, pin._hoverT or 0)
    end
    if pin._lastFlip == flip then
      return
    end
    pin._lastFlip = flip
    if spec[3] > 0 and pin.drop.SetTexCoord then
      pin.drop:SetTexCoord(0, 1, flip and 1 or 0, flip and 0 or 1)
    end
    local relPoint, yOff = spec[3] == 0 and "CENTER" or (flip and "BOTTOM" or "TOP"), spec[3] == 0 and 0 or (flip and spec[6] or -spec[6])
    UITheme.Repoint(pin.icon, "CENTER", pin, relPoint, 0, yOff)
    UITheme.Repoint(pin.glow, "CENTER", pin, relPoint, 0, yOff)
    UITheme.Repoint(pin.priceBg, flip and "TOP" or "BOTTOM", pin, flip and "BOTTOM" or "TOP", 0, flip and -1 or 1)
  end

  -- Pins are pooled by index and reused across refreshes; the price pill is painted once here.
  GetOrCreatePin = function(idx, canvas)
    if idx > MAX_PINS then
      return nil
    end
    local createFrame = CreateFrame
    local pin = WMP.pins[idx]
    if pin or not IsFunc(createFrame) then
      return pin
    end
    if CheckCombatLockdown() then
      return nil
    end
    local theme = UITheme
    pin = createFrame("Button", "OpenSummonMapPin" .. idx, canvas)
    pin:SetSize(40, 54)
    SetStrataSafe(pin, ResolveMapStrata(_G.WorldMapFrame))
    if canvas.GetFrameLevel and pin.SetFrameLevel then
      pin:SetFrameLevel(max(2600, SafeFrameLevel(canvas) + 300))
    end
    pin:RegisterForClicks("LeftButtonUp")
    local glow = CreatePinTex(pin, "BACKGROUND", -1, "Interface\\Cooldown\\star4", 44, "TOP", -18)
    if glow.SetBlendMode then
      glow:SetBlendMode("ADD")
    end
    if glow.SetVertexColor then
      glow:SetVertexColor(0.68, 0.36, 1, 0.14)
    end
    local drop = CreatePinTex(pin, "ARTWORK", 0, theme.ASSETS.pin_drop, 54)
    local icon = CreatePinTex(pin, "ARTWORK", 2, theme.ASSETS.logo64, 26, "TOP", -18)
    local ring = CreatePinTex(pin, "ARTWORK", 3, theme.WOW.goldRing, 30)
    ring:Hide()
    local shadow = pin:CreateTexture(nil, "BACKGROUND", nil, -2)
    theme.SetSolid(shadow, { 0.02, 0.02, 0.05, 0.8 })
    local pill = createFrame("Frame", nil, pin, "BackdropTemplate")
    pill:SetSize(46, 15)
    pill:SetPoint("BOTTOM", pin, "TOP", 0, 1)
    theme.PaintBackdrop(pill, { 0.067, 0.078, 0.125, 0.96 }, { 0.95, 0.78, 0.25, 0.95 }, "pill")
    shadow:SetPoint("TOPLEFT", pill, "TOPLEFT", 1, -1)
    shadow:SetPoint("BOTTOMRIGHT", pill, "BOTTOMRIGHT", 1, -2)
    local priceText = pill:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    priceText:SetPoint("CENTER", 0, 0)
    pin.glow, pin.drop, pin.icon, pin.ring, pin.priceBg, pin.priceText, pin.priceShadow = glow, drop, icon, ring, pill, priceText, shadow
    pin._hoverGoal, pin._hoverT, pin._hoverLevel, pin._lastFlip, pin._md = 0, 0, 0, false, "large"
    pin:SetScript("OnClick", OnPinClick)
    pin:SetScript("OnEnter", OnPinEnter)
    pin:SetScript("OnLeave", OnPinLeave)
    pin:SetScript("OnHide", ResetPinHover)
    WMP.pins[idx] = pin
    return pin
  end

  -- Indexes bookable Quick Ride locations by destination key.
  BuildQrByDest = function(locs)
    if type(locs) ~= "table" then
      return nil
    end
    local byKey = {}
    for i = 1, #locs do
      local loc = locs[i]
      if loc.qrAvailable and loc.key and loc.key ~= "" then
        byKey[loc.key] = loc
      end
    end
    return byKey
  end

  -- Fairness: fully penalized locations lose to any unpenalized one, then the cheaper price wins.
  local function BestQrOffer(loc, best, bestPen, bestPrice)
    if not loc then
      return best, bestPen, bestPrice
    end
    local pen, price = loc.allPenalized == true, max(0, floor(Num(loc.qrPrice, 0)))
    if not best or (bestPen and not pen) or (bestPen == pen and price < bestPrice) then
      return loc, pen, price
    end
    return best, bestPen, bestPrice
  end

  local function FindBestQuickRide(cluster, qrByDest)
    if not cluster or not cluster.hasQuickRide or type(qrByDest) ~= "table" then
      return nil
    end
    local best, bestPen, bestPrice, drivers = nil, true, 0, cluster.drivers
    if drivers then
      for i = 1, #drivers do
        local drv = drivers[i]
        if IsQuickRideEligible(drv) then
          local key = (drv.destKey and drv.destKey ~= "") and drv.destKey or select(2, OS.Places.Normalize(Str(drv.dest, "")))
          if key ~= "" then
            best, bestPen, bestPrice = BestQrOffer(qrByDest[key], best, bestPen, bestPrice)
          end
        end
      end
    end
    if not best then
      local key = (cluster.destKey and cluster.destKey ~= "") and cluster.destKey or select(2, OS.Places.Normalize(Str(cluster.dest, "")))
      if key ~= "" then
        best = qrByDest[key]
      end
    end
    return best
  end

  -- True while the rider has let this driver down recently (see OS.FairSort).
  local function IsLetDownDriver(drv, now)
    local letDown = OS.db and OS.db.rider and OS.db.rider.letDown
    if not letDown or not drv or not drv.key then
      return false
    end
    local isActive = OS.FairSort and OS.FairSort.IsLetDownActive
    if not IsFunc(isActive) then
      return false
    end
    local altKey = OS.AltRealmlessKey and OS.AltRealmlessKey(drv.key) or nil
    return not not isActive(letDown[drv.key] or (altKey and letDown[altKey]), now)
  end

  -- Picks what a click on this cluster books: a Quick Ride, the best open driver,
  -- a busy or chat driver, or a MageSS-only fallback. Cheapest unpenalized wins at each step.
  ComputeOffer = function(cluster, qrByDest)
    local clusterDest = Str(cluster.dest, "")
    local clusterKey = (cluster.destKey and cluster.destKey ~= "") and cluster.destKey or nil
    local normName = ""
    if not clusterKey or clusterDest == "" then
      normName, clusterKey = OS.Places.Normalize(clusterDest)
    end
    local drivers, now = cluster.drivers or EMPTY_DRIVERS, OS.Epoch()
    local mage, magePrice, mageCount, magePen, best, bestPrice, bestPaid, bestPen, busy, chat = nil, nil, 0, true, nil, 0, false, true
    for i = 1, #drivers do
      local drv = drivers[i]
      local hasSeat = HasFreeSeat(drv)
      if not drv.readOnly then
        local letDown
        if drv.mageScroll == true and drv.state == "open" and hasSeat then
          mageCount = mageCount + 1
          letDown = IsLetDownDriver(drv, now)
          local price = max(0, floor(Num(drv.magePrice, 0)))
          if not mage or (magePen and not letDown) or (magePen == letDown and (price < magePrice or (price == magePrice and Num(drv.queue, 0) < Num(mage.queue, 0)))) then
            mage, magePrice, magePen = drv, price, letDown
          end
        end
        if drv.warlockOpen ~= false then
          if drv.state == "open" and hasSeat then
            if letDown == nil then
              letDown = IsLetDownDriver(drv, now)
            end
            local price = max(0, floor(Num(drv.price, 0)))
            if price > 0 or IsFreeAdapter(drv) then
              if not bestPaid or (bestPen and not letDown) or (bestPen == letDown and price < bestPrice) then
                best, bestPrice, bestPaid, bestPen = drv, price, true, letDown
              end
            elseif not best or (not bestPaid and bestPen and not letDown) then
              best, bestPrice, bestPen = drv, 0, letDown
            end
          elseif not busy and (drv.state == "busy" or (drv.state == "open" and not hasSeat)) then
            busy = drv
          end
        end
      elseif not chat then
        chat = drv
      end
    end
    local qrLoc
    if cluster.hasQuickRide and OS.Rider and IsFunc(OS.Rider.GetQuickBookLocations) then
      qrLoc = FindBestQuickRide(cluster, qrByDest or BuildQrByDest(OS.Rider.GetQuickBookLocations()))
    end
    if qrLoc then
      local qrPrice, qrPen = max(0, floor(Num(qrLoc.qrPrice, 0))), qrLoc.allPenalized == true
      if not best or not bestPaid or (bestPen and not qrPen) or (bestPen == qrPen and qrPrice <= bestPrice) then
        return {
          isQuick = true, isFree = false, dest = qrLoc.name, destKey = qrLoc.key, price = qrPrice,
          qrCount = qrLoc.qrCount, count = cluster.count,
          driver = (qrLoc.qrDrivers and qrLoc.qrDrivers[1]) or drivers[1],
          canBook = true, isChat = false, mageDriver = mage, magePrice = magePrice, mageCount = mageCount,
          onlyMage = false, mageOnlyUnavail = false,
        }
      end
    end
    local primary = best or busy or chat or drivers[1] or nil
    local canBook = (primary ~= nil and not primary.readOnly and primary.warlockOpen ~= false and (primary.state == "open" or primary.state == "busy"))
    local isChat = (primary ~= nil and primary.readOnly == true)
    local isFree = not not (canBook and IsFreeAdapter(primary))
    local onlyMage = (mage ~= nil and not canBook and not isChat)
    local mageOnlyUnavail = (not onlyMage and not canBook and not isChat and primary ~= nil and primary.warlockOpen == false)
    local shown = onlyMage and mage or primary
    local destName = shown and Str(shown.dest, "") or ""
    destName = destName ~= "" and destName or ((clusterDest ~= "" and clusterDest) or (normName ~= "" and normName) or "Summon")
    local destKey = (shown and shown.destKey and shown.destKey ~= "") and shown.destKey or clusterKey
    if not destKey or destKey == "" then
      destKey = select(2, OS.Places.Normalize(destName))
    end
    return {
      isQuick = false, isFree = isFree, dest = destName, destKey = destKey,
      price = mageOnlyUnavail and 0 or ((canBook and bestPaid) and bestPrice or ((primary and Num(primary.price, 0)) or cluster.minPrice or 0)),
      driver = primary, count = cluster.count or 1, canBook = canBook, isChat = isChat,
      mageDriver = mage, magePrice = magePrice, mageCount = mageCount,
      onlyMage = onlyMage, mageOnlyUnavail = mageOnlyUnavail,
    }
  end
end

-- ==== World Map Popover Singleton (Block 3) ====

local UpdatePopover

do
  local DEFAULT_DIVIDER_COLOR = { 0.62, 0.52, 0.3, 0.9 }
  local GOLD_DIVIDER_COLOR = { 0.984, 0.749, 0.141, 0.3 }
  -- Reused snapshot of the shown offer; Refresh compares it to decide keep or close.
  local popMeta = {}

  -- Builds OpenSummonMapPopover with its request, MageSS, browse and close buttons.
  -- All backdrops come from UITheme at build time and never change afterwards.
  local function EnsurePopover()
    local createFrame = CreateFrame
    local pop = WMP.popover
    if pop or not IsFunc(createFrame) then
      return pop
    end
    local theme = UITheme
    pop = createFrame("Frame", "OpenSummonMapPopover", _G.WorldMapFrame or UIParent, "BackdropTemplate")
    pop:SetSize(308, 192)
    SetStrataSafe(pop, ResolveMapStrata(_G.WorldMapFrame, true))
    pop:SetFrameLevel(9100)
    pop:EnableMouse(true)
    if pop.SetClampedToScreen then
      pop:SetClampedToScreen(true)
    end
    theme.ApplyWindowChrome(pop, { compact = true })

    local closeBtn = createFrame("Button", nil, pop, "BackdropTemplate")
    closeBtn:SetSize(20, 20)
    closeBtn:SetPoint("TOPRIGHT", pop, "TOPRIGHT", -30, -16)
    theme.ApplyButtonStyle(closeBtn, "danger")
    closeBtn.text = closeBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    closeBtn.text:SetPoint("CENTER", 0, 0)
    closeBtn.text:SetText("X")
    closeBtn:SetScript("OnClick", function()
      WMP.HidePopover()
    end)
    pop.closeBtn = closeBtn

    pop.priceTxt = pop:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    pop.priceTxt:SetPoint("TOPRIGHT", pop, "TOPRIGHT", -56, -18)
    local function MakeLine(font, y, relFrame, relPoint, x2, y2)
      local line = pop:CreateFontString(nil, "OVERLAY", font)
      line:SetPoint("TOPLEFT", pop, "TOPLEFT", 28, y)
      line:SetPoint("TOPRIGHT", relFrame, relPoint, x2, y2)
      if line.SetJustifyH then
        line:SetJustifyH("LEFT")
      end
      if line.SetWordWrap then
        line:SetWordWrap(false)
      end
      return line
    end
    pop.titleTxt, pop.badgeTxt = MakeLine("GameFontNormal", -16, pop.priceTxt, "TOPLEFT", -6, 0), MakeLine("GameFontHighlightSmall", -36, pop, "TOPRIGHT", -28, -36)

    local divider = pop:CreateTexture(nil, "BORDER", nil, 1)
    theme.SetSolid(divider, theme.PALETTE.divider)
    divider:SetPoint("TOPLEFT", pop, "TOPLEFT", 22, -56)
    divider:SetPoint("TOPRIGHT", pop, "TOPRIGHT", -22, -56)
    divider:SetHeight(1)
    pop.divider = divider

    local reqBtn = createFrame("Button", "OpenSummonMapReqBtn", pop)
    reqBtn:SetSize(264, 52)
    reqBtn:SetPoint("TOP", pop, "TOP", 0, -68)
    reqBtn.text = reqBtn:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    theme.ApplySummonButton(reqBtn)
    reqBtn:SetScript("OnClick", function(btn)
      if btn._osDimmed then
        return
      end
      local offer = pop.offer
      if not offer then
        WMP.HidePopover()
        return
      end
      if offer.isQuick then
        OS.Rider.QuickRideLocation(offer.destKey, offer.price)
        WMP.HidePopover()
      elseif offer.canBook and offer.driver then
        local ok, err = OS.Rider.BookDriver(offer.driver)
        if not ok and (err == "send_failed" or err == "paused" or err == "invalid") then
          OS.Print("Book failed: " .. Str(err, "error"))
        end
        WMP.HidePopover()
      elseif offer.isChat and offer.driver then
        local chat = OS.AdapterHost and OS.AdapterHost.Get("chat")
        if chat and chat.OpenWhisper then
          chat.OpenWhisper(offer.driver.name, offer.driver.dest)
        end
        WMP.HidePopover()
      end
    end)
    pop.reqBtn = reqBtn

    local mageBtn = createFrame("Button", "OpenSummonMapMageBtn", pop, "BackdropTemplate")
    mageBtn:SetSize(264, 30)
    mageBtn:SetPoint("TOP", reqBtn, "BOTTOM", 0, -8)
    mageBtn.text = mageBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    mageBtn.text:SetPoint("CENTER", 0, 0)
    mageBtn.text:SetText("Request MageSS")
    mageBtn:SetScript("OnEnter", function(btn)
      local tip, offer = _G.GameTooltip, pop.offer
      if not tip or not offer or not offer.mageDriver then
        return
      end
      local mage = offer.mageDriver
      local priceTxt = offer.magePrice == 0 and "FREE" or FormatMoney(offer.magePrice)
      tip:SetOwner(btn, "ANCHOR_TOP")
      tip:AddLine("MageSS (Mage Scroll Service)", 0.36, 0.78, 1)
      tip:AddLine("Driver: " .. Str(mage.name, "?") .. " · " .. priceTxt, 0.9, 0.92, 0.98)
      if IsFunc(OS.CanUseMageScroll) then
        local ready, reason, cdLeft = OS.CanUseMageScroll()
        if ready then
          tip:AddLine("Ready — click to request MageSS teleport", 0.3, 0.88, 0.45)
        elseif reason == "not_mage" then
          tip:AddLine("Requires Mage class", 0.95, 0.4, 0.4)
        elseif reason == "not_resting" then
          tip:AddLine("Must be Resting in a city/inn", 0.98, 0.75, 0.25)
        elseif reason == "no_scroll" then
          tip:AddLine("Need Scroll of Liminal Passage", 0.98, 0.75, 0.25)
        elseif reason == "scroll_cd" then
          tip:AddLine("Scroll on cooldown (" .. floor(Num(cdLeft, 0)) .. "s)", 0.98, 0.75, 0.25)
        else
          tip:AddLine("Unavailable right now", 0.95, 0.4, 0.4)
        end
      end
      tip:Show()
    end)
    mageBtn:SetScript("OnLeave", theme.OwnedTip)
    mageBtn:SetScript("OnHide", theme.OwnedTip)
    theme.ApplyButtonStyle(mageBtn, "blue")
    mageBtn:SetScript("OnClick", function()
      local offer = pop.offer
      if offer and offer.mageDriver and OS.Rider and OS.Rider.BookMageScroll then
        local booked = OS.Rider.BookMageScroll(offer.mageDriver)
        if booked then
          WMP.HidePopover()
        end
      end
    end)
    mageBtn:Hide()
    pop.mageBtn = mageBtn

    -- Third argument tells the driver list to show Mage-only rows.
    local browseBtn = createFrame("Button", nil, pop, "BackdropTemplate")
    browseBtn:SetSize(248, 24)
    browseBtn:SetPoint("BOTTOM", pop, "BOTTOM", 0, 22)
    theme.ApplyButtonStyle(browseBtn, "default")
    browseBtn.text = browseBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    browseBtn.text:SetPoint("CENTER", 0, 0)
    browseBtn:SetScript("OnClick", function()
      local offer = pop.offer
      WMP.HidePopover()
      if offer and OS.MainWindow and OS.MainWindow.OpenDriversFiltered then
        OS.MainWindow.OpenDriversFiltered(offer.dest, (offer.onlyMage and offer.mageDriver and offer.mageDriver.key) or (offer.driver and offer.driver.key) or nil, offer.onlyMage or offer.mageOnlyUnavail)
      end
    end)
    pop.browseBtn = browseBtn

    pop:Hide()
    WMP.popover = pop
    return pop
  end

  function WMP.HidePopover()
    if WMP.popover then
      UITheme.SetButtonAttention(WMP.popover.reqBtn, false)
      UITheme.OwnedTip(WMP.popover.mageBtn)
      WMP.popover:Hide()
    end
    WMP._activePin, WMP._popMeta = nil, nil
  end

  -- Fills the popover for one pin. Accent switches gold/purple through UITheme only;
  -- the height grows from 192 to 232 when a MageSS row is shown.
  UpdatePopover = function(pop, pin, offer, mapID)
    local theme = UITheme
    offer = offer or ComputeOffer(pin.cluster)
    pop.offer, WMP._activePin = offer, pin
    popMeta.mapID, popMeta.x, popMeta.y, popMeta.isQr, popMeta.onlyMage, popMeta.price, popMeta.dKey, popMeta.mKey, popMeta.mPrice =
      mapID or WMP._lastMapID, pin.cluster and pin.cluster.x or nil, pin.cluster and pin.cluster.y or nil,
      not not offer.isQuick, not not offer.onlyMage, offer.price or 0,
      (offer.driver and offer.driver.key) or "", (offer.mageDriver and offer.mageDriver.key) or "", offer.magePrice or 0
    WMP._popMeta = popMeta
    local priceStr, accent = FormatMoney(offer.price, (offer.isQuick or offer.isFree) and "Free" or nil), offer.isQuick and "gold" or "purple"
    theme.SetWindowChromeAccent(pop, accent)
    theme.SetSummonButtonAccent(pop.reqBtn, accent)
    if pop.divider then
      theme.SetSolid(pop.divider, offer.isQuick and GOLD_DIVIDER_COLOR or DEFAULT_DIVIDER_COLOR)
    end
    pop.titleTxt:SetText("|cfff8fafc" .. OS.TruncUtf8(offer.dest, 20) .. "|r")
    if offer.onlyMage then
      local mageTxt = offer.magePrice == 0 and "FREE" or FormatMoney(offer.magePrice)
      pop.priceTxt:SetText("|cff38bdf8" .. mageTxt .. "|r")
      pop.badgeTxt:SetText("|cff38bdf8" .. OS.TruncUtf8(Str(offer.mageDriver.name, "Driver"), 16) .. " · MageSS|r")
    elseif offer.mageOnlyUnavail then
      pop.priceTxt:SetText("|cff94a3b8MageSS|r")
      pop.badgeTxt:SetText("|cff94a3b8" .. OS.TruncUtf8(Str(offer.driver and offer.driver.name, "Driver"), 18) .. " · MageSS|r")
    else
      pop.priceTxt:SetText((offer.isQuick and "|cfffbbf24" or "|cfff8fafc") .. priceStr .. "|r")
      if offer.isQuick then
        pop.badgeTxt:SetText("|cfffbbf24QUICK RIDE · " .. tostring(offer.qrCount) .. " open|r")
      elseif offer.driver then
        local seatsTxt = (offer.driver.seats ~= nil and not IsSecret(offer.driver.seats)) and (" · " .. tostring(offer.driver.seats) .. " seats") or ""
        pop.badgeTxt:SetText("|cff94a3b8" .. OS.TruncUtf8(Str(offer.driver.name, "Driver"), 18) .. seatsTxt .. "|r")
      end
    end
    pop.reqBtn.text:SetText("Request Summon")
    local sub = pop.reqBtn.sub
    if sub then
      if offer.isQuick then
        sub:SetText("Quick Ride · " .. priceStr)
      elseif offer.canBook and offer.driver then
        sub:SetText(priceStr .. " · " .. OS.TruncUtf8(Str(offer.driver.name, ""), 18))
      elseif offer.isChat then
        sub:SetText("Whisper [Chat] driver")
      elseif offer.onlyMage then
        sub:SetText("MageSS only — use blue button")
      elseif offer.mageOnlyUnavail then
        sub:SetText("MageSS unavailable · browse below")
      else
        sub:SetText("Driver paused · browse below")
      end
    end
    theme.SetSummonButtonDim(pop.reqBtn, not (offer.isQuick or offer.canBook or offer.isChat))
    theme.SetButtonAttention(pop.reqBtn, false)
    if offer.mageDriver ~= nil then
      pop:SetSize(308, 232)
      if pop.mageBtn then
        local mageTxt = offer.magePrice == 0 and "FREE" or FormatMoney(offer.magePrice)
        pop.mageBtn.text:SetText("Request MageSS (" .. mageTxt .. ")")
        theme.ApplyButtonStyle(pop.mageBtn, "blue")
        if not pop.mageBtn:IsShown() then
          pop.mageBtn:Show()
        end
      end
    else
      pop:SetSize(308, 192)
      if pop.mageBtn and pop.mageBtn:IsShown() then
        pop.mageBtn:Hide()
      end
    end
    pop.browseBtn.text:SetText(offer.count > 1 and ("Browse drivers (" .. offer.count .. ")") or "Browse list")
    -- Open away from the right edge so the popover stays on the map.
    if (pin.cluster.x or 0) > 0.65 then
      theme.Repoint(pop, "TOPRIGHT", pin, "TOPLEFT", -22, 16)
    else
      theme.Repoint(pop, "TOPLEFT", pin, "TOPRIGHT", 22, 16)
    end
    if not pop:IsShown() then
      pop:Show()
    end
  end

  -- Clicking the active pin again closes the popover.
  function WMP.ShowPopover(pin)
    if not pin or not pin.cluster then
      return
    end
    if WMP._activePin == pin and WMP.popover and WMP.popover:IsShown() then
      WMP.HidePopover()
      return
    end
    if CheckCombatLockdown() then
      return
    end
    local pop = EnsurePopover()
    if not pop then
      return
    end
    if _G.GameTooltip then
      _G.GameTooltip:Hide()
    end
    local mapFrame = _G.WorldMapFrame
    EnsureParent(pop, mapFrame)
    pop._st = nil
    SetStrataSafe(pop, ResolveMapStrata(mapFrame, true))
    pop:SetFrameLevel(9100)
    local mapID = WMP._lastMapID
    if not mapID and mapFrame and IsFunc(mapFrame.GetMapID) then
      local ok, id = pcall(mapFrame.GetMapID, mapFrame)
      mapID = ok and OptNum(id) or nil
    end
    UpdatePopover(pop, pin, pin._offer, mapID)
  end
end

-- ==== World Map Toggle Button Singleton (Block 4) ====

do
  local function ShowToggleTooltip(btn)
    local tip, enabled = _G.GameTooltip, IsPinsEnabled()
    if not tip then
      return
    end
    tip:SetOwner(btn, "ANCHOR_LEFT")
    tip:AddLine("OpenSummons Map Pins: " .. (enabled and "ON" or "OFF"), 1, 0.82, 0)
    tip:AddLine("Click to toggle world map summon pins (/os mappins).", 0.85, 0.85, 0.9)
    tip:Show()
  end

  local function HideToggleTooltip(btn)
    btn.hl:Hide()
    UITheme.OwnedTip(btn)
  end

  local function OnToggleClick()
    OS.EnsureDB()
    OS.db.ui.showMapPins = not IsPinsEnabled()
    WMP.Refresh()
    WMP.SyncToggleBtn()
    local mainWindow = OS.MainWindow
    if mainWindow and mainWindow.frame and mainWindow.frame:IsShown() and mainWindow.RefreshSettings then
      mainWindow.RefreshSettings()
    end
  end

  local function OnToggleEnter(btn)
    btn.hl:Show()
    ShowToggleTooltip(btn)
  end

  -- Creates or re-syncs OpenSummonWorldMapToggle, the map corner on/off button
  -- that mirrors OS.db.ui.showMapPins.
  function WMP.SyncToggleBtn(strata)
    local mapFrame = _G.WorldMapFrame
    if not mapFrame then
      return nil
    end
    local btn = WMP.toggleBtn
    if btn then
      if EnsureParent(btn, mapFrame, 9050) == false then
        return btn
      end
    elseif IsFunc(CreateFrame) then
      if CheckCombatLockdown() then
        return nil
      end
      local theme = UITheme
      local wow = theme.WOW
      btn = CreateFrame("Button", "OpenSummonWorldMapToggle", mapFrame)
      btn:SetSize(28, 28)
      btn:RegisterForClicks("LeftButtonUp")
      btn:SetFrameLevel(9050)
      btn.bg, btn.icon, btn.ring, btn.hl = CreatePinTex(btn, "BACKGROUND", -1, wow.mmBg, 24), CreatePinTex(btn, "ARTWORK", 1, theme.ASSETS.logo64, 20), CreatePinTex(btn, "OVERLAY", 1, wow.goldRing, 30), CreatePinTex(btn, "OVERLAY", 2, wow.mmHl, 30)
      btn.hl:SetBlendMode("ADD")
      btn.hl:Hide()
      btn:SetScript("OnClick", OnToggleClick)
      btn:SetScript("OnEnter", OnToggleEnter)
      btn:SetScript("OnLeave", HideToggleTooltip)
      btn:SetScript("OnHide", HideToggleTooltip)
      WMP.toggleBtn = btn
    else
      return nil
    end
    -- Sit inside the scroll container when it exists, else fall back to the map frame corner.
    local scroll = mapFrame.ScrollContainer
    local hasScroll = type(scroll) == "table" and IsFunc(scroll.GetRight)
    local anchor, yOff = hasScroll and scroll or mapFrame, hasScroll and -38 or -62
    SetStrataSafe(btn, strata or ResolveMapStrata(mapFrame))
    if btn._r ~= anchor then
      btn._r = anchor
      UITheme.Repoint(btn, "TOPRIGHT", anchor, "TOPRIGHT", -8, yOff)
    end
    local enabled = IsPinsEnabled()
    if btn._on ~= enabled then
      btn._on = enabled
      local icon, ring, level = btn.icon, btn.ring, enabled and 1 or 0.45
      if icon.SetDesaturated then
        icon:SetDesaturated(not enabled)
      end
      icon:SetVertexColor(level, level, enabled and 1 or 0.5, enabled and 1 or 0.85)
      ring:SetVertexColor(level, enabled and 0.86 or 0.45, enabled and 0.25 or 0.5, enabled and 1 or 0.8)
      -- Refresh the tooltip text live when this button currently owns it.
      if UITheme.OwnedTip(btn, 1) then
        ShowToggleTooltip(btn)
      end
    end
    if not btn:IsShown() then
      btn:Show()
    end
    return btn
  end
end

-- ==== Refresh, Pin Rendering, Rescale & Events (Block 5) ====

do
  local HookMap
  local refreshPending = false

  -- Earliest moment a free-ride cooldown or let-down mark expires (let-downs last one day),
  -- so cached clusters are recomputed when a Free label should change.
  local function NextCooldownExpiry()
    local rider = OS.db and OS.db.rider
    local now, nextExp = OS.Epoch(), nil
    if type(rider) == "table" then
      if type(rider.freeCooldown) == "table" then
        for _, untilTs in pairs(rider.freeCooldown) do
          if type(untilTs) == "number" and untilTs > now and (not nextExp or untilTs < nextExp) then
            nextExp = untilTs
          end
        end
      end
      if type(rider.letDown) == "table" then
        for _, markTs in pairs(rider.letDown) do
          if type(markTs) == "number" then
            local expires = floor(markTs) + 86401
            if expires > now and (not nextExp or expires < nextExp) then
              nextExp = expires
            end
          end
        end
      end
    end
    return nextExp
  end

  local function IsMapShown()
    local mapFrame = _G.WorldMapFrame
    if not mapFrame or not IsFunc(mapFrame.IsShown) then
      return false
    end
    local ok, shown = pcall(mapFrame.IsShown, mapFrame)
    return not not (ok and not IsSecret(shown) and shown)
  end

  local function GetMapCanvas()
    local scroll = _G.WorldMapFrame and _G.WorldMapFrame.ScrollContainer
    local canvas = scroll and scroll.Child
    return (type(canvas) == "table" and IsFunc(canvas.GetWidth) and IsFunc(canvas.CreateTexture)) and canvas or nil
  end

  local function GetMapDims(mapFrame, canvas)
    local okID, mapID = pcall(mapFrame.GetMapID, mapFrame)
    local okW, width = pcall(canvas.GetWidth, canvas)
    local okH, height = pcall(canvas.GetHeight, canvas)
    return okID and FiniteNum(mapID) or 0, okW and Num(width, 0) or 0, okH and Num(height, 0) or 0
  end

  -- Pins counter-scale the canvas zoom so they keep a constant screen size;
  -- OpenMap smooth zoom adds a gentle 0.85..1.25 growth factor.
  local function ComputePinScale(mapFrame, canvas, openApi)
    local scale, scroll = nil, mapFrame and mapFrame.ScrollContainer
    if scroll and IsFunc(scroll.GetCanvasScale) then
      local ok, v = pcall(scroll.GetCanvasScale, scroll)
      scale = ok and FiniteNum(v) or nil
    end
    if (not scale or scale <= 0) and canvas and IsFunc(canvas.GetScale) then
      local ok, v = pcall(canvas.GetScale, canvas)
      scale = ok and FiniteNum(v) or nil
    end
    if not scale or scale <= 0 then
      return 1
    end
    local zoomFactor = 1
    if openApi and IsFunc(openApi.GetView) then
      local ok, _, _, zoom = pcall(openApi.GetView)
      zoom = ok and FiniteNum(zoom) or nil
      if zoom and zoom > 0 then
        zoomFactor = max(0.85, min(1.25, 0.85 + 0.12 * math.log(max(1, zoom))))
      end
    end
    return max(0.01, min(25, zoomFactor / scale))
  end

  -- Compares pin and scroll-container centers in one coordinate space (effective-scale ratio).
  -- Any lookup failure counts as visible so the popover is never closed by mistake.
  local function IsPinInViewport(pin)
    local scroll = _G.WorldMapFrame and _G.WorldMapFrame.ScrollContainer
    if not pin or not scroll or not pin.GetCenter or not scroll.GetLeft then
      return true
    end
    local okC, px, py = pcall(pin.GetCenter, pin)
    local okL, left = pcall(scroll.GetLeft, scroll)
    local okR, right = pcall(scroll.GetRight, scroll)
    local okT, top = pcall(scroll.GetTop, scroll)
    local okB, bottom = pcall(scroll.GetBottom, scroll)
    if not (okC and okL and okR and okT and okB) then
      return true
    end
    px, py, left, right, top, bottom = OptNum(px), OptNum(py), OptNum(left), OptNum(right), OptNum(top), OptNum(bottom)
    if not (px and py and left and right and top and bottom) or right <= left or top <= bottom then
      return true
    end
    local okPS, pinScale = pcall(pin.GetEffectiveScale, pin)
    local okSS, scrollScale = pcall(scroll.GetEffectiveScale, scroll)
    pinScale, scrollScale = okPS and OptNum(pinScale), okSS and OptNum(scrollScale)
    if pinScale and scrollScale and pinScale > 0 and scrollScale > 0 then
      local ratio = pinScale / scrollScale
      px, py = px * ratio, py * ratio
    end
    return px >= left and px <= right and py >= bottom and py <= top
  end

  -- Signature of the last drawn viewport; pass store=true to remember a new one.
  local function ViewCacheHit(width, height, scale, level, mode, strata, store)
    width, height, scale = floor(width + 0.5), floor(height + 0.5), floor(scale * 10000 + 0.5)
    local hit = WMP._vW == width and WMP._vH == height and WMP._vS == scale and WMP._vL == level and WMP._vSz == mode and WMP._vSt == strata
    if store and not hit then
      WMP._vW, WMP._vH, WMP._vS, WMP._vL, WMP._vSz, WMP._vSt = width, height, scale, level, mode, strata
    end
    return hit
  end

  -- Positions one pin on the canvas; every frame call is dirty-checked for the 0.5s refresh tick.
  local function PlacePin(pin, canvas, cluster, mapW, mapH, scale, level, mode, strata)
    mode = mode or GetMapIconSize()
    local reparented = EnsureParent(pin, canvas)
    if reparented == false then
      return
    elseif reparented then
      pin._lastLevel, pin._lastCanvas = nil, nil
    end
    SetStrataSafe(pin, strata)
    if pin.SetFrameLevel and pin._lastLevel ~= level then
      pin._lastLevel = level
      pin:SetFrameLevel(level)
    end
    if pin.SetScale and pin._lastScale ~= scale then
      pin._lastScale = scale
      pin:SetScale(scale)
    end
    local flip = (cluster.y or 0.5) < FLIP_Y
    ApplyPinModeAndFlip(pin, flip, mode)
    local anchor, px, py = (mode == "logo") and "CENTER" or (flip and "TOP" or "BOTTOM"), (cluster.x * mapW) / scale, -(cluster.y * mapH) / scale
    if pin._lastCanvas ~= canvas or pin._lastPx ~= px or pin._lastPy ~= py or pin._lastAnchor ~= anchor then
      pin._lastCanvas, pin._lastPx, pin._lastPy, pin._lastAnchor = canvas, px, py, anchor
      UITheme.Repoint(pin, anchor, canvas, "TOPLEFT", px, py)
    end
  end

  -- Draws pins 1..#clusters with fresh offers and price labels, then pools the rest.
  local function RenderClusterPins(canvas, clusters, mapW, mapH, scale, level, mode, strata, qrByDest)
    for i = 1, #clusters do
      local cluster, pin = clusters[i], GetOrCreatePin(i, canvas)
      if pin then
        -- A pin reused for a different spot must not keep a stale hover glow.
        if pin._lastCx ~= nil and (pin._lastCx ~= cluster.x or pin._lastCy ~= cluster.y) and (pin._hoverGoal ~= 0 or pin._hoverT ~= 0) then
          ResetPinHover(pin)
        end
        local offer = ComputeOffer(cluster, qrByDest)
        pin.cluster, pin._offer, pin._lastCx, pin._lastCy = cluster, offer, cluster.x, cluster.y
        PlacePin(pin, canvas, cluster, mapW, mapH, scale, level, mode, strata)
        local isQuick, onlyMage, mageOnlyUnavail = offer.isQuick, offer.onlyMage, offer.mageOnlyUnavail
        local label = onlyMage and (offer.magePrice == 0 and "FREE" or FormatMoney(offer.magePrice)) or (mageOnlyUnavail and "Mage" or FormatMoney(offer.price, (isQuick or offer.isFree) and "Free" or nil))
        -- A leading "~" marks a cluster price as "from".
        label = (not isQuick and not onlyMage and not mageOnlyUnavail and cluster.count > 1) and ("~" .. label) or label
        local text = (isQuick and "|cfffbbf24" or (onlyMage and "|cff38bdf8" or (cluster.hasOpen and "|cfffef08a" or "|cff94a3b8"))) .. label .. "|r"
        if pin._lastPriceTxt ~= text then
          pin._lastPriceTxt = text
          pin.priceText:SetText(text)
        end
        pin._ll = #label
        UpdatePriceBgWidth(pin, mode, #label)
        local hoverT = pin._hoverT or 0
        if hoverT > 0 then
          pin._lastGlowMode = nil
          TintPin(pin, hoverT)
        else
          local glowMode = isQuick and 2 or (onlyMage and 3 or (cluster.hasOpen and 1 or 0))
          if pin._lastGlowMode ~= glowMode then
            pin._lastGlowMode = glowMode
            TintPin(pin, 0)
          end
        end
        if not pin:IsShown() then
          pin:Show()
        end
      end
    end
    for i = #clusters + 1, #WMP.pins do
      local pin = WMP.pins[i]
      pin.cluster, pin._offer, pin._lastCx, pin._lastCy = nil, nil, nil, nil
      ResetPinHover(pin)
      if pin:IsShown() then
        pin:Hide()
      end
    end
  end

  local function HasDriver(cluster, key)
    for i = 1, #cluster.drivers do
      if cluster.drivers[i].key == key then
        return true
      end
    end
    return false
  end

  -- Keeps an open popover only if a pin still holds the offered driver (or sits at the same
  -- spot) with the same destination, offer type and driver, and no higher price; otherwise
  -- closes it.
  local function ReconcileOpenPopover(mapID, clusters, qrByDest)
    if not (WMP.popover and WMP.popover:IsShown()) then
      return
    end
    local oldOffer, meta = WMP.popover.offer, WMP._popMeta
    local matchPin, matchOffer
    if oldOffer and meta and meta.x and meta.y and (not meta.mapID or meta.mapID == mapID) then
      -- Centroids move when drivers join or the zoom changes, so follow the offered driver first.
      local key = meta.onlyMage and meta.mKey or meta.dKey
      for i = 1, #clusters do
        local pin = WMP.pins[i]
        local cluster = pin and pin.cluster
        if pin and cluster and pin:IsShown() then
          local dx, dy = (cluster.x or 0) - meta.x, (cluster.y or 0) - meta.y
          if (key ~= "" and HasDriver(cluster, key)) or ((meta.isQr or key == "") and (dx * dx + dy * dy) <= 0.0001) then
            local offer = pin._offer or ComputeOffer(cluster, qrByDest)
            local sameDest
            if oldOffer.destKey ~= "" and offer.destKey ~= "" then
              sameDest = (oldOffer.destKey == offer.destKey)
            else
              sameDest = (Str(oldOffer.dest, ""):lower() == Str(offer.dest, ""):lower())
            end
            if sameDest then
              matchPin, matchOffer = pin, offer
              break
            end
          end
        end
      end
    end
    local dKey = matchOffer and matchOffer.driver and matchOffer.driver.key or ""
    local mKey = matchOffer and matchOffer.mageDriver and matchOffer.mageDriver.key or ""
    if not matchPin or not IsPinInViewport(matchPin)
      or meta.isQr ~= (matchOffer.isQuick == true)
      or meta.onlyMage ~= (matchOffer.onlyMage == true)
      or (not meta.isQr and not meta.onlyMage and meta.dKey ~= "" and dKey ~= meta.dKey)
      or (not meta.onlyMage and (matchOffer.price or 0) > (meta.price or 0))
      or (meta.mKey ~= "" and (mKey ~= meta.mKey or (matchOffer.magePrice or 0) > (meta.mPrice or 0))) then
      WMP.HidePopover()
    else
      UpdatePopover(WMP.popover, matchPin, matchOffer, mapID)
    end
  end

  function WMP.HideAll()
    WMP._dVer, WMP._vW, WMP._lastMapID, WMP._cachedClusters, WMP._nextCdExp, WMP._lastCanvas = nil, nil, nil, nil, nil, nil
    WMP.HidePopover()
    for i = 1, #WMP.pins do
      local pin = WMP.pins[i]
      pin.cluster, pin._offer, pin._lastCx, pin._lastCy = nil, nil, nil, nil
      ResetPinHover(pin)
      pin:Hide()
    end
  end

  -- Zoom/pan path: re-places existing pins; clusters are only rebuilt when the zoom or icon
  -- size changed enough to alter which pins overlap.
  function WMP.RescalePins()
    local mapFrame = _G.WorldMapFrame
    if not mapFrame or not IsMapShown() then
      WMP.HideAll()
      return
    end
    local canvas = GetMapCanvas()
    if not canvas then
      WMP.HideAll()
      return
    end
    if not WMP._cachedClusters or not WMP._lastMapID or WMP._lastCanvas ~= canvas then
      WMP.Refresh()
      return
    end
    local mapID, mapW, mapH = GetMapDims(mapFrame, canvas)
    if mapID <= 0 or mapW <= 0 or mapH <= 0 then
      WMP.HideAll()
      return
    end
    if mapID ~= WMP._lastMapID then
      WMP.Refresh()
      return
    end
    local scale, mode, strata = ComputePinScale(mapFrame, canvas, GetOpenMapAPI()), GetMapIconSize(), ResolveMapStrata(mapFrame)
    local level = WMP._lastLevel or max(2600, SafeFrameLevel(canvas) + 300)
    local _, _, gapSig = GridStep(mapW, mapH, scale, mode)
    if gapSig ~= WMP._gapSig then
      WMP.Refresh()
      return
    end
    if ViewCacheHit(mapW, mapH, scale, level, mode, strata, true) then
      return
    end
    for i = 1, #WMP._cachedClusters do
      local pin = WMP.pins[i]
      if pin and pin:IsShown() then
        PlacePin(pin, canvas, WMP._cachedClusters[i], mapW, mapH, scale, level, mode, strata)
      end
    end
    if WMP.popover and WMP.popover:IsShown() and not IsPinInViewport(WMP._activePin) then
      WMP.HidePopover()
    end
  end

  -- Main entry point, called on map events and every 0.5s while the map is shown.
  -- Cheap path: when the driver version, map, faction, view and pin-gap signatures are all
  -- unchanged, pins are only re-placed; otherwise clusters and offers are rebuilt.
  function WMP.Refresh()
    local mapFrame = _G.WorldMapFrame
    if not mapFrame or not IsFunc(mapFrame.IsShown) then
      return
    end
    if not WMP._hooked or WMP._hookedMap ~= mapFrame then
      HookMap()
    end
    if not IsMapShown() then
      WMP.HideAll()
      return
    end
    local strata = ResolveMapStrata(mapFrame)
    WMP.SyncToggleBtn(strata)
    if not IsPinsEnabled() then
      if WMP._dVer ~= "hidden" then
        WMP.HideAll()
        WMP._dVer = "hidden"
      end
      return
    end
    local canvas = GetMapCanvas()
    if not canvas then
      WMP.HideAll()
      return
    end
    local mapID, mapW, mapH = GetMapDims(mapFrame, canvas)
    if mapID <= 0 or mapW <= 0 or mapH <= 0 then
      WMP.HideAll()
      return
    end
    WMP._lastMapID = mapID
    local pop = WMP.popover
    if pop and pop:IsShown() then
      local activePin, meta = WMP._activePin, WMP._popMeta
      if (meta and meta.mapID and meta.mapID ~= mapID) or not activePin or not activePin:IsShown() or not IsPinInViewport(activePin) then
        WMP.HidePopover()
      else
        EnsureParent(pop, mapFrame, 9100)
        SetStrataSafe(pop, ResolveMapStrata(mapFrame, true))
      end
    end
    local openApi = GetOpenMapAPI()
    local scale = ComputePinScale(mapFrame, canvas, openApi)
    -- Stay above OpenMap's stitched art layer, capped below the popover level.
    local level = max(2600, SafeFrameLevel(canvas) + 300)
    if openApi and IsFunc(openApi.ArtTopLevel) then
      local ok, artTop = pcall(openApi.ArtTopLevel)
      artTop = ok and FiniteNum(artTop) or nil
      if artTop and (artTop + 10) > level then
        level = min(9000, floor(artTop + 10))
      end
    end
    WMP._lastLevel = level
    local getVer = OS.AdapterHost and IsFunc(OS.AdapterHost.GetDriversVersion) and OS.AdapterHost.GetDriversVersion or nil
    local ver = getVer and getVer() or nil
    local faction = OS.PlayerFaction()
    local sigOk, sig, sigStable = (ver ~= nil), "0", false
    if openApi and sigOk then
      local viewSig = OpenMapViewSig(openApi, mapID) or (WMP._cachedClusters and OpenMapPinSig(openApi, mapID, WMP._cachedClusters) or nil)
      if viewSig then
        sig, sigStable = viewSig, true
      else
        sigOk = false
      end
    end
    local mode = GetMapIconSize()
    local gapX, gapY, gapSig = GridStep(mapW, mapH, scale, mode)
    local viewHit = ViewCacheHit(mapW, mapH, scale, level, mode, strata, true)
    local cdExpired = (WMP._nextCdExp ~= nil and OS.Epoch() >= WMP._nextCdExp)
    local recompute = (cdExpired or not (sigOk and WMP._dVer == ver and WMP._dMap == mapID and WMP._dFac == faction and WMP._dSt == sig) or WMP._gapSig ~= gapSig or WMP._cachedClusters == nil)
    if not recompute and WMP._lastCanvas == canvas and viewHit then
      return
    end
    if not recompute then
      WMP._lastCanvas = canvas
      for i = 1, #WMP._cachedClusters do
        local pin = WMP.pins[i]
        if pin then
          PlacePin(pin, canvas, WMP._cachedClusters[i], mapW, mapH, scale, level, mode, strata)
        end
      end
      if WMP.popover and WMP.popover:IsShown() and not IsPinInViewport(WMP._activePin) then
        WMP.HidePopover()
      end
      return
    end
    local clusters, qrByDest = WMP.ComputePins(mapID, openApi or false, gapX, gapY), nil
    WMP._gapSig = gapSig
    if OS.Rider and IsFunc(OS.Rider.GetQuickBookLocations) then
      for i = 1, #clusters do
        if clusters[i].hasQuickRide then
          qrByDest = BuildQrByDest(OS.Rider.GetQuickBookLocations())
          break
        end
      end
    end
    -- Only cache under a signature that is still valid after the rebuild.
    local newVer = getVer and getVer() or ver
    if openApi and not sigStable and newVer ~= nil then
      local pinSig = OpenMapPinSig(openApi, mapID, clusters)
      if pinSig then
        sig, sigStable = pinSig, true
      end
    end
    if newVer ~= nil and (not openApi or sigStable) then
      WMP._dVer, WMP._dMap, WMP._dFac, WMP._dSt = newVer, mapID, faction, sig
    else
      WMP._dVer = nil
    end
    WMP._cachedClusters, WMP._nextCdExp, WMP._lastCanvas = clusters, NextCooldownExpiry(), canvas
    RenderClusterPins(canvas, clusters, mapW, mapH, scale, level, mode, strata, qrByDest)
    ReconcileOpenPopover(mapID, clusters, qrByDest)
  end

  local function FlushCoalescedRefresh()
    refreshPending = false
    if IsMapShown() then
      WMP.Refresh()
    end
  end

  -- Bursts of data events collapse into one refresh 0.2s later.
  local function ScheduleRefresh()
    if refreshPending or not IsMapShown() then
      return
    end
    refreshPending = true
    OS.After(0.2, FlushCoalescedRefresh)
  end

  local function OnMapChanged()
    WMP.HidePopover()
    WMP.Refresh()
  end

  -- Hooks WorldMapFrame once; re-hooks automatically if the frame is ever replaced.
  HookMap = function()
    local mapFrame = _G.WorldMapFrame
    if not mapFrame or (WMP._hooked and WMP._hookedMap == mapFrame) or not IsFunc(mapFrame.HookScript) then
      return
    end
    WMP._hooked, WMP._hookedMap = true, mapFrame
    mapFrame:HookScript("OnShow", WMP.Refresh)
    mapFrame:HookScript("OnHide", WMP.HideAll)
    mapFrame:HookScript("OnSizeChanged", WMP.Refresh)
    local hook = hooksecurefunc
    if IsFunc(hook) then
      for _, method in ipairs({ "OnMapChanged", "SetMapID" }) do
        if IsFunc(mapFrame[method]) then
          hook(mapFrame, method, OnMapChanged)
        end
      end
      if IsFunc(mapFrame.OnCanvasScaleChanged) then
        hook(mapFrame, "OnCanvasScaleChanged", WMP.RescalePins)
      end
      for _, method in ipairs({ "Maximize", "Minimize" }) do
        if IsFunc(mapFrame[method]) then
          hook(mapFrame, method, WMP.Refresh)
        end
      end
      local scroll = mapFrame.ScrollContainer
      if scroll then
        for _, method in ipairs({ "OnCanvasScaleChanged", "SetCanvasScale", "ZoomIn", "ZoomOut" }) do
          if IsFunc(scroll[method]) then
            hook(scroll, method, WMP.RescalePins)
          end
        end
      end
    end
    WMP.SyncToggleBtn()
  end

  -- New driver data invalidates the cluster cache (unless pins are switched off).
  local function OnDataChanged()
    if WMP._dVer ~= "hidden" then
      WMP._dVer = nil
    end
    if refreshPending then
      return
    end
    ScheduleRefresh()
  end

  OS.On("DRIVERS_CHANGED", OnDataChanged)
  OS.On("RIDER_CHANGED", function()
    if OS.Rider and OS.Rider.active then
      WMP.HidePopover()
    end
    OnDataChanged()
  end)
  -- Saved data is ready after /reload; draw cached pins right away.
  OS.On("DB_READY", function()
    HookMap()
    WMP.Refresh()
  end)
  OS.RegisterEvent("PLAYER_LOGIN", HookMap)
  -- Replay work that combat lockdown deferred.
  OS.RegisterEvent("PLAYER_REGEN_ENABLED", function()
    if WMP._pendCombat then
      WMP._pendCombat, WMP._dVer, WMP._vW, WMP._lastCanvas = nil, nil, nil, nil
      WMP.SyncToggleBtn()
      if IsMapShown() then
        WMP.Refresh()
      end
    end
  end)
  OS.Every(0.5, function()
    if IsMapShown() then
      WMP.Refresh()
    end
  end)
end
