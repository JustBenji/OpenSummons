local _, OS = ...

-- ==== Module Setup & Hot-Path Locals ====

local FairSort = {}
OS.FairSort = FairSort

local TRIM_PATTERN = "^%s*(.-)%s*$"
local EMPTY_TABLE = {}

-- Cached stdlib and Core/Init helpers for inner-loop merge and sort paths.
local floor = math.floor
local max = math.max
local min = math.min
local huge = math.huge
local tsort = table.sort
local byte = string.byte
local tType = type
local pairs = pairs
local tostring = tostring

local IsSecret = OS.IsSecret
local OptNum = OS.OptNum
local Num = OS.Num
local Str = OS.Str
local Key = OS.Key
local AltRealmlessKey = OS.AltRealmlessKey

local function FiniteNum(val)
  if tType(val) == "number" and not IsSecret(val) and val == val and val ~= huge and val ~= -huge then
    return val
  end
  return Num(val, 0)
end

local function NonNegInt(val)
  return max(0, floor(FiniteNum(val)))
end

local function IsOpenState(sighting)
  local state = Str(sighting.state, "open")
  return state == "open" or state:lower() == "open"
end

-- ==== Tie-Break Hash & State Ranking ====

-- Deterministic pure-Lua 5.1 hourly hash so equal drivers rotate fairly each hour.
-- Memoized per (hour, dest, key) and bounded at 1024 entries to keep sort hot paths fast.
local TieHash
do
  local INT32_MAX = 2147483647
  local tieCache = {}
  local tieCount = 0
  local tieHour = nil

  function TieHash(driverKey, dest, hour)
    hour = floor(FiniteNum(hour))
    if hour ~= tieHour then
      tieHour = hour
      tieCache = {}
      tieCount = 0
    end

    local normKey = Str(driverKey, "")
    local normDest = Str(dest, "")
    if normKey:find("[A-Z]") then
      normKey = normKey:lower()
    end
    if normDest:find("[A-Z]") then
      normDest = normDest:lower()
    end

    local destBucket = tieCache[normDest]
    local cached = destBucket and destBucket[normKey]
    if cached ~= nil then
      return cached
    end

    local seed = tostring(hour) .. "|" .. normKey .. "|" .. normDest
    local hash = 5381
    for idx = 1, #seed do
      hash = (hash * 33 + byte(seed, idx)) % INT32_MAX
    end
    for _ = 1, 2 do
      local lo = hash % 65536
      local hi = floor(hash / 65536)
      hash = (lo * 48271 + hi * 65537 + lo * hi) % INT32_MAX
    end

    if tieCount >= 1024 then
      tieCache = {}
      tieCount = 0
      destBucket = nil
    end
    if not destBucket then
      destBucket = {}
      tieCache[normDest] = destBucket
    end
    destBucket[normKey] = hash
    tieCount = tieCount + 1
    return hash
  end

  FairSort.TieHash = TieHash
end

-- Six-tier availability rank:
-- 1 = open, empty queue; 2 = open, queued; 3 = open, explicitly 0 seats (nil seats = unknown);
-- 4 = busy; 5 = paused; 6 = offline or unknown fallback.
local function StateRank(state, queue, seats)
  state = Str(state, "")
  if state ~= "open" and state ~= "busy" and state ~= "paused" then
    state = state:lower()
  end
  if state == "open" then
    if seats ~= nil then
      local parsedSeats = OptNum(seats)
      if parsedSeats ~= nil and floor(parsedSeats) <= 0 then
        return 3
      end
    end
    return floor(FiniteNum(queue)) <= 0 and 1 or 2
  elseif state == "busy" then
    return 4
  elseif state == "paused" then
    return 5
  end
  return 6
end
FairSort.StateRank = StateRank

-- ==== Merge Precedence & Sparse Enrichment ====

local function OptNonNegInt(val)
  local parsed = OptNum(val)
  if parsed ~= nil then
    return max(0, floor(parsed))
  end
  return nil
end

local function ShallowCopy(src)
  local copy = {}
  for k, v in pairs(src) do
    copy[k] = v
  end
  return copy
end

local function NormalizedDestKey(sighting)
  local destKey = Str(sighting.destKey, ""):lower():match(TRIM_PATTERN) or ""
  if destKey ~= "" then
    return destKey
  end
  local dest = Str(sighting.dest, ""):lower():match(TRIM_PATTERN) or ""
  if dest ~= "" and OS.Places and tType(OS.Places.Normalize) == "function" then
    local _, normalizedKey = OS.Places.Normalize(dest)
    return normalizedKey
  end
  return dest
end

-- Enriches a winning sighting with missing or native-authoritative fields from a losing sighting.
-- All enrichment requires matching normalized destinations so cross-hub stale fields never leak.
local function PreserveSparse(dst, src)
  local dstIsThirdPartyStructured = not dst.readOnly and dst.adapterId ~= "native"
  local dstOpen = IsOpenState(dst)
  local srcOpen = IsOpenState(src)
  local sameDestVerified = nil

  -- Live native MageSS metadata overrides third-party structured sightings for the same destination.
  local srcHasNativeMage = (src.adapterId == "native" and srcOpen) or src._msNat == true
  if dstIsThirdPartyStructured and src.mageScroll == true and srcHasNativeMage then
    if NormalizedDestKey(dst) ~= NormalizedDestKey(src) then
      return
    end
    sameDestVerified = true
    dst.mageScroll = true
    dst.magePrice = NonNegInt(src.magePrice)
    dst.resting = src.resting == true
    dst._msNat = true
  end

  local srcSeats = OptNonNegInt(src.seats)
  local wantSeats = dst.seats == nil and srcSeats ~= nil
  local wantNote = (dst.note == nil or IsSecret(dst.note) or dst.note == "")
    and src.note ~= nil
    and not IsSecret(src.note)
    and tType(src.note) == "string"
    and src.note ~= ""
  local wantQuickRide = not dst.quickRide
    and dstIsThirdPartyStructured
    and src.quickRide == true
    and Num(src.driverLevel, 0) >= 20
    and Num(dst.queue, 0) == 0
    and Num(src.queue, 0) == 0
    and (dst.seats == nil or Num(dst.seats, 0) > 0)
    and (srcSeats == nil or srcSeats > 0)
    and dstOpen
    and srcOpen
    and (NonNegInt(dst.price) == 0) == (NonNegInt(src.price) == 0)
  local srcX, srcY = Num(src.x, 0), Num(src.y, 0)
  local wantCoords = Num(dst.mapID, 0) <= 0
    and Num(src.mapID, 0) > 0
    and not (srcX == 0 and srcY == 0)
  local wantWarlockClosed = dstIsThirdPartyStructured
    and (src.adapterId == "native" or src._woNat)
    and src.warlockOpen == false
  local wantMageScroll = not dst.mageScroll
    and dstIsThirdPartyStructured
    and src.mageScroll == true
    and dstOpen
    and srcOpen

  if not (wantSeats or wantNote or wantQuickRide or wantCoords or wantMageScroll or wantWarlockClosed)
    or (not sameDestVerified and NormalizedDestKey(dst) ~= NormalizedDestKey(src))
  then
    return
  end

  if wantSeats then
    dst.seats = srcSeats
  end
  if wantNote then
    dst.note = src.note
  end
  if wantQuickRide then
    dst.quickRide = true
    dst.driverLevel = floor(Num(src.driverLevel, 0))
  end
  if wantCoords then
    dst.mapID = floor(Num(src.mapID, 0))
    dst.x = srcX
    dst.y = srcY
  end
  if wantMageScroll then
    dst.mageScroll = true
    dst.magePrice = NonNegInt(src.magePrice)
    dst.resting = src.resting == true
  end
  if wantWarlockClosed then
    dst.warlockOpen = false
    dst._woNat = true
  end
end

local AdapterRank
do
  local ADAPTER_RANK = {
    native = 4,
    wuber = 3,
    wyft = 2,
    sumunion = 1,
  }

  function AdapterRank(adapterId)
    return ADAPTER_RANK[adapterId] or 0
  end
end

local function CompareAdapters(a, b)
  local rankA, rankB = AdapterRank(a), AdapterRank(b)
  if rankA ~= rankB then
    return rankA > rankB
  end
  return Str(a, "") < Str(b, "")
end

-- Tracks live native "open" sightings (including transitive _openNat inherited across merges).
local function HasOpenNativePrecedence(sighting, isOpen)
  return (not sighting.readOnly and sighting.adapterId == "native" and isOpen)
    or sighting._openNat == true
end

-- Returns true if candidate sighting should replace incumbent during multi-adapter merge:
-- structured beats read-only chat; live open native beats non-open third-party; then newer ts,
-- higher adapter rank (native > wuber > wyft > sumunion), and lexical adapterId tie-break.
local function ShouldReplace(cur, cand)
  local curReadOnly = not not cur.readOnly
  local candReadOnly = not not cand.readOnly
  if curReadOnly ~= candReadOnly then
    return curReadOnly
  end

  local curIsNative = cur.adapterId == "native"
  local candIsNative = cand.adapterId == "native"
  local curOpen = IsOpenState(cur)
  local candOpen = IsOpenState(cand)
  if HasOpenNativePrecedence(cur, curOpen) and not candIsNative and not candOpen then
    return false
  end
  if HasOpenNativePrecedence(cand, candOpen) and not curIsNative and not curOpen then
    return true
  end

  local curTs, candTs = Num(cur.ts, 0), Num(cand.ts, 0)
  if candTs ~= curTs then
    return candTs > curTs
  end

  local curRank, candRank = AdapterRank(cur.adapterId), AdapterRank(cand.adapterId)
  if candRank ~= curRank then
    return candRank > curRank
  end
  return Str(cand.adapterId, "") < Str(cur.adapterId, "")
end
FairSort.ShouldReplace = ShouldReplace

-- ==== Let-Down, Quick Ride & Location Sorting ====

local function IsLetDownActive(tsOrFlag, nowEpoch)
  return tsOrFlag == true or (tType(tsOrFlag) == "number" and (nowEpoch - tsOrFlag) <= 86400)
end
FairSort.IsLetDownActive = IsLetDownActive

-- Dynamic Quick Ride ceiling: min(supplyCurve, roundedMedian) clamped to [1000, 20000] copper.
function FairSort.QuickRidePrice(driverCount, recentPrices)
  local count = floor(Num(driverCount, 0))
  if count <= 0 then
    return nil
  end
  local supplyPrice = (count <= 2 and 20000)
    or (count <= 5 and 15000)
    or (count <= 9 and 10000)
    or max(1000, 5000 - floor((count - 10) / 2) * 1000)

  if tType(recentPrices) == "table" and #recentPrices > 0 then
    local positivePrices = {}
    for idx = 1, #recentPrices do
      local price = floor(Num(recentPrices[idx], 0))
      if price > 0 then
        positivePrices[#positivePrices + 1] = price
      end
    end
    local nPrices = #positivePrices
    if nPrices > 0 then
      tsort(positivePrices)
      local median = (nPrices % 2 == 1)
        and positivePrices[(nPrices + 1) / 2]
        or floor((positivePrices[nPrices / 2] + positivePrices[nPrices / 2 + 1]) / 2)
      return min(supplyPrice, max(1000, min(20000, floor(median / 1000) * 1000)))
    end
  end
  return supplyPrice
end

do
  local function CompareLocation(a, b)
    local aPenalized, bPenalized = not not a.allPenalized, not not b.allPenalized
    if aPenalized ~= bPenalized then
      return not aPenalized
    end
    if a.availTier ~= b.availTier then
      return a.availTier < b.availTier
    end
    local aPrice, bPrice = NonNegInt(a.displayPrice), NonNegInt(b.displayPrice)
    if (a.availTier or 2) > 1 and (aPrice > 0) ~= (bPrice > 0) then
      return aPrice > 0
    end
    if aPrice ~= bPrice then
      return aPrice < bPrice
    end
    local aFree, bFree = FiniteNum(a.freeCount), FiniteNum(b.freeCount)
    if aFree ~= bFree then
      return aFree > bFree
    end
    local aOpen, bOpen = FiniteNum(a.openBookableCount), FiniteNum(b.openBookableCount)
    if aOpen ~= bOpen then
      return aOpen > bOpen
    end
    local aQueue, bQueue = FiniteNum(a.minQueue), FiniteNum(b.minQueue)
    if aQueue ~= bQueue then
      return aQueue < bQueue
    end
    return Str(a.key, "") < Str(b.key, "")
  end

  function FairSort.SortLocations(locations)
    local sorted = {}
    if tType(locations) ~= "table" then
      return sorted
    end
    for idx = 1, #locations do
      sorted[idx] = locations[idx]
    end
    tsort(sorted, CompareLocation)
    return sorted
  end
end

-- ==== Multi-Adapter Merge ====

do
  local function CloneDriverSighting(raw, key, hadPrice, sources)
    local copy = ShallowCopy(raw)
    copy.key = key
    copy.name = OS.CleanName(raw.name or key)
    copy.price = NonNegInt(raw.price)
    copy._hadPrice = hadPrice
    copy.queue = NonNegInt(raw.queue)
    copy.seats = OptNonNegInt(raw.seats)
    copy.sources = sources
    return copy
  end

  local function MergeSighting(byKey, raw)
    if tType(raw) ~= "table" then
      return
    end
    local key = Key(raw.key or raw.name)
    if key == "" or Str(raw.state, "open"):lower() == "offline" then
      return
    end

    local hadPrice = raw.price ~= nil and not IsSecret(raw.price)
    local slotKey = key
    local existing = byKey[key]
    if not existing then
      local altKey = AltRealmlessKey(key)
      if altKey and byKey[altKey] then
        slotKey = altKey
        existing = byKey[altKey]
      end
    end
    if not existing then
      byKey[key] = CloneDriverSighting(raw, key, hadPrice, raw.adapterId and { raw.adapterId } or {})
      return
    end

    local adapterId = raw.adapterId
    if adapterId then
      local seen = false
      for idx = 1, #existing.sources do
        if existing.sources[idx] == adapterId then
          seen = true
          break
        end
      end
      if not seen then
        existing.sources[#existing.sources + 1] = adapterId
      end
    end

    if ShouldReplace(existing, raw) then
      local replacement = CloneDriverSighting(raw, key, hadPrice, existing.sources)
      if not hadPrice and existing._hadPrice and existing.price > 0 then
        replacement.price = existing.price
        replacement._hadPrice = true
      end
      if HasOpenNativePrecedence(existing, IsOpenState(existing)) and IsOpenState(replacement) then
        replacement._openNat = true
      end
      PreserveSparse(replacement, existing)
      if slotKey ~= key then
        byKey[slotKey] = nil
      end
      byKey[key] = replacement
    else
      if not existing._hadPrice and hadPrice and Num(raw.price, 0) > 0 then
        existing.price = floor(Num(raw.price, 0))
        existing._hadPrice = true
      end
      if HasOpenNativePrecedence(raw, IsOpenState(raw)) and IsOpenState(existing) then
        existing._openNat = true
      end
      PreserveSparse(existing, raw)
    end
  end

  function FairSort.Merge(byAdapter, factionFilter)
    if tType(byAdapter) ~= "table" then
      return {}
    end
    local filter = (tType(factionFilter) == "string" and factionFilter ~= "") and factionFilter or nil
    local byKey = {}
    local adapterIds = {}
    for adapterId in pairs(byAdapter) do
      adapterIds[#adapterIds + 1] = adapterId
    end
    if #adapterIds > 1 then
      tsort(adapterIds, CompareAdapters)
    end

    for idx = 1, #adapterIds do
      local entries = byAdapter[adapterIds[idx]]
      if tType(entries) == "table" then
        for _, entry in pairs(entries) do
          if not filter or (tType(entry) == "table" and entry.faction == filter) then
            MergeSighting(byKey, entry)
          end
        end
      end
    end

    -- Strip transient merge flags before returning merged driver rows.
    local merged = {}
    for _, entry in pairs(byKey) do
      entry._hadPrice, entry._msNat, entry._woNat, entry._openNat = nil, nil, nil, nil
      if #entry.sources > 1 then
        tsort(entry.sources, CompareAdapters)
      end
      merged[#merged + 1] = entry
    end
    return merged
  end
end

-- ==== Fair 9-Field Driver Sort ====

do
  -- Reusable positional decorator rows [1..10] avoid per-sort table allocation in hot paths.
  local DECOR_POOL = {}

  -- Fixed 9-field total order:
  -- (1) letDown asc -> (2) fav desc -> (3) StateRank asc -> (4) pricePriority desc ->
  -- (5) price asc -> (6) queue asc -> (7) readOnly asc -> (8) TieHash asc -> (9) key asc.
  local function CompareDecorated(a, b)
    if a[1] ~= b[1] then return not a[1] end
    if a[2] ~= b[2] then return a[2] end
    if a[3] ~= b[3] then return a[3] < b[3] end
    if a[4] ~= b[4] then return a[4] end
    if a[5] ~= b[5] then return a[5] < b[5] end
    if a[6] ~= b[6] then return a[6] < b[6] end
    if a[7] ~= b[7] then return not a[7] end
    if a[8] ~= b[8] then return a[8] < b[8] end
    return a[9] < b[9]
  end

  function FairSort.Sort(drivers, opts)
    local sorted = {}
    if tType(drivers) ~= "table" then
      return sorted
    end
    local count = #drivers
    if count <= 1 then
      if count == 1 then
        sorted[1] = drivers[1]
      end
      return sorted
    end

    local optsTable = tType(opts) == "table" and not IsSecret(opts) and opts or EMPTY_TABLE
    local favs = tType(optsTable.favs) == "table" and not IsSecret(optsTable.favs) and optsTable.favs or EMPTY_TABLE
    local letDown = tType(optsTable.letDown) == "table" and not IsSecret(optsTable.letDown) and optsTable.letDown or EMPTY_TABLE
    local useMagePrice = not IsSecret(optsTable.priceField) and optsTable.priceField == "magePrice"
    local priceKey = useMagePrice and "magePrice" or "price"
    local hour = optsTable.hour
    local epoch = optsTable.epoch
    local dest = Str(optsTable.dest, "")
    if hour == nil then
      hour = OS.CurrentHour()
    end
    if epoch == nil then
      epoch = OS.Epoch()
    end

    local decorated = {}
    for idx = 1, count do
      local driver = drivers[idx]
      local key = Key(driver.key or driver.name)
      local altKey = AltRealmlessKey(key)
      local price = NonNegInt(driver[priceKey])
      local queue = NonNegInt(driver.queue)
      local row = DECOR_POOL[idx]
      if not row then
        row = {}
        DECOR_POOL[idx] = row
      end
      row[1] = IsLetDownActive(letDown[key], epoch) or (altKey ~= nil and IsLetDownActive(letDown[altKey], epoch))
      row[2] = not not (favs[key] or (altKey ~= nil and favs[altKey]))
      row[3] = StateRank(driver.state, queue, driver.seats)
      -- MageSS ranks 0c free hosts ahead of paid hosts; Warlocks rank priced hosts ahead of 0c Ask.
      row[4] = useMagePrice or price > 0
      row[5] = price
      row[6] = queue
      row[7] = not not driver.readOnly
      row[8] = TieHash(key, dest ~= "" and dest or Str(driver.dest, ""), hour)
      row[9] = key
      row[10] = driver
      decorated[idx] = row
    end

    tsort(decorated, CompareDecorated)
    for idx = 1, count do
      local row = decorated[idx]
      sorted[idx] = row[10]
      row[10] = nil
    end
    return sorted
  end
end
