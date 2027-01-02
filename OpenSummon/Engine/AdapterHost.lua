local _, OS = ...

-- ==== Module Setup & Hot-Path Locals ====

-- Unified driver directory, TTL pruning, request routing, health/fix backend,
-- reload cache persistence, and SmarterFilter search. All callbacks on
-- OS.AdapterHost use dot syntax (never colon syntax).
local Host = {}
OS.AdapterHost = Host

local floor = math.floor
local max = math.max
local min = math.min
local type = type
local pcall = pcall
local pairs = pairs

local Str = OS.Str
local Num = OS.Num
local OptNum = OS.OptNum
local Key = OS.Key
local Sanitize = OS.Sanitize
local IsSecret = OS.IsSecret

-- ==== Secret Guards & Shared Predicates ====

-- Secret-safe equality check (guards untrusted booleans before comparisons).
local function safeEq(val, target)
  return not IsSecret(val) and val == target
end

-- Secret-safe table check before indexing or calling next()/pairs().
local function safeTable(val)
  return type(val) == "table" and not IsSecret(val)
end

local function isFunc(val)
  return type(val) == "function"
end

local function isDriverBlocked(driverKey)
  return OS.Block and OS.Block.IsBlocked(driverKey, "driver") or false
end

local function hasBlocklist()
  local bl = OS.Block and OS.db and OS.db.blocklist
  return safeTable(bl) and next(bl) ~= nil
end

-- ==== Adapter Registry, TTL & Directory State ====

local adapters = {}
local adapterOrder = {}
local sightings = {}
local sightingCounts = {}

local ADAPTER_PRIORITY = {
  native = 4,
  wuber = 3,
  wyft = 2,
  sumunion = 1,
}

local ACTIVE_STATES = {
  open = 1,
  busy = 1,
  paused = 1,
}

local function adapterPriority(adapterId)
  return ADAPTER_PRIORITY[adapterId] or 0
end

local function getAdapterTtl(adapterId, adapter)
  adapter = adapter or adapters[adapterId]
  if adapter and adapter.readOnly then
    return 120
  end
  if adapterId == "wuber" or adapterId == "wyft" then
    return 660
  end
  return adapterId == "sumunion" and 720 or 180
end

-- Combat-deferred actions and periodic shift heartbeat timer.
local nextHeartbeatAt = 0
local deferredBroadcast = false
local deferredDisableClose = {}
local deferredClose = nil
local forceEnabledAdapterId = nil

-- Directory version counter and 4 isolated query/merge caches.
local driversVersion = 0
local insideDriversChanged = nil
local riderCacheDefault = nil
local riderCacheFiltered = nil
local objectiveCache = nil
local mergedCache = nil
local EMPTY = {}

function Host.GetDriversVersion()
  return driversVersion
end

local function bumpVersion()
  driversVersion = driversVersion + 1
  riderCacheDefault = nil
  riderCacheFiltered = nil
  objectiveCache = nil
  mergedCache = nil
end

local function emitDriversChanged()
  local prev = insideDriversChanged
  insideDriversChanged = true
  OS.Emit("DRIVERS_CHANGED")
  insideDriversChanged = prev
end

local function decrementCount(adapterId)
  sightingCounts[adapterId] = max(0, (sightingCounts[adapterId] or 1) - 1)
end

local function removeSighting(adapterId, driverKey)
  local bucket = sightings[adapterId]
  if not bucket or driverKey == "" then
    return false
  end
  local altKey = OS.AltRealmlessKey(driverKey)
  local removed = false
  if bucket[driverKey] ~= nil then
    bucket[driverKey] = nil
    decrementCount(adapterId)
    removed = true
  end
  if altKey and bucket[altKey] ~= nil then
    bucket[altKey] = nil
    decrementCount(adapterId)
    removed = true
  end
  if removed then
    bumpVersion()
    emitDriversChanged()
  end
  return removed
end

local function scheduleHeartbeat(now)
  nextHeartbeatAt = (now or OS.Now()) + 60 + math.random(-10, 10)
end

-- Preserve nil seats (unknown) distinct from 0 (group full).
local function clampSeats(val)
  local parsed = OptNum(val)
  return parsed ~= nil and min(39, max(0, floor(parsed))) or nil
end

local function emitNetworksChanged()
  OS.Emit("NETWORKS_CHANGED")
end

local function clampInt(val, maxVal)
  return min(maxVal, max(0, floor(Num(val, 0))))
end

local function sanitizeCoords(data)
  local mapID = floor(Num(data.mapID, 0))
  local x = Num(data.x, 0)
  local y = Num(data.y, 0)
  if mapID <= 0 or mapID > 100000 or x < 0 or x > 1 or y < 0 or y > 1 or (x == 0 and y == 0) then
    return 0, 0, 0
  end
  return mapID, x, y
end

-- ==== Adapter Registration & Lifecycle ====

function Host.Register(adapter)
  if type(adapter) ~= "table" or type(adapter.id) ~= "string" or adapter.id == "" then
    return false
  end
  local id = adapter.id:lower()
  if not adapters[id] then
    adapterOrder[#adapterOrder + 1] = id
  end
  adapters[id] = adapter
  sightings[id] = sightings[id] or {}
  sightingCounts[id] = sightingCounts[id] or 0

  if OS.db and OS.db.adapters and OS.db.adapters[id] == nil then
    OS.db.adapters[id] = not not adapter.enabledDefault
  end
  if isFunc(adapter.Init) then
    pcall(adapter.Init, adapter, Host)
  end
  bumpVersion()
  return true
end

function Host.Get(id)
  return type(id) == "string" and (adapters[id] or adapters[id:lower()]) or nil
end

function Host.List()
  local out = {}
  for idx = 1, #adapterOrder do
    out[idx] = adapters[adapterOrder[idx]]
  end
  return out
end

function Host.IsEnabled(id)
  local adapter = type(id) == "string" and (adapters[id] or adapters[id:lower()]) or nil
  if not adapter then
    return false
  end
  if forceEnabledAdapterId == adapter.id then
    return true
  end
  local dbAdapters = OS.db and OS.db.adapters
  if dbAdapters and dbAdapters[adapter.id] ~= nil then
    return not not dbAdapters[adapter.id]
  end
  return not not adapter.enabledDefault
end

function Host.SetEnabled(id, enabled)
  local adapter = Host.Get(id)
  if not adapter then
    return false
  end
  local adapterId = adapter.id
  local wantOn = not not enabled
  local wasOn = Host.IsEnabled(adapterId)
  local dbAdapters = OS.db and OS.db.adapters

  if wantOn then
    deferredDisableClose[adapterId] = nil
  end
  if not wantOn and not wasOn then
    if dbAdapters then
      dbAdapters[adapterId] = false
    end
    return true
  end

  if not wantOn then
    if OS.ChannelOutbox and isFunc(OS.ChannelOutbox.PurgeAdapter) then
      OS.ChannelOutbox.PurgeAdapter(adapterId)
    end
    if wasOn and not adapter.readOnly and OS.Driver and isFunc(OS.Driver.EvictAdapterQueue) then
      pcall(OS.Driver.EvictAdapterQueue, adapterId)
    end
    if
      wasOn
      and not adapter.readOnly
      and not OS.IsTestMode()
      and not (adapterId == "sumunion" and isFunc(adapter.SetEnabled))
      and OS.Driver
      and isFunc(OS.Driver.IsBroadcasting)
      and OS.Driver.IsBroadcasting()
      and isFunc(adapter.CloseShift)
    then
      local shift = OS.Driver.GetShift()
      if OS.IsRestricted() then
        deferredDisableClose[adapterId] = shift
      else
        pcall(adapter.CloseShift, adapter, shift)
      end
    end
  end

  if dbAdapters then
    dbAdapters[adapterId] = wantOn
  end
  if not wantOn then
    sightings[adapterId] = {}
    sightingCounts[adapterId] = 0
  end
  if isFunc(adapter.SetEnabled) then
    pcall(adapter.SetEnabled, adapter, wantOn)
  end
  bumpVersion()
  emitNetworksChanged()
  emitDriversChanged()
  return true
end

-- ==== Sighting Ingest & Pruning ====

function Host.ReportDriver(adapterIdArg, data)
  local adapter = Host.Get(adapterIdArg)
  if not adapter or not Host.IsEnabled(adapter.id) or type(data) ~= "table" then
    return false
  end
  local adapterReadOnly = adapter.readOnly
  local adapterId = adapter.id

  local rawName = OS.FullName(OS.Plain(data.rawName) or data.name)
  local hasHyphen = rawName:find("-", 1, true) ~= nil
  local dispName = hasHyphen and OS.CleanName(rawName) or rawName
  local driverKey = Key(rawName)
  local selfKey = Key(OS.PlayerName())
  if
    driverKey == ""
    or (selfKey ~= "" and driverKey == selfKey)
    or (hasHyphen and selfKey:find(" ", 1, true) and OS.IsSelf(rawName))
  then
    return false
  end
  if OS.IsOtherRuleset(rawName) then
    return false
  end

  local rawFaction = data.faction
  local faction = (
    type(rawFaction) == "string"
    and not IsSecret(rawFaction)
    and (rawFaction == "H" or rawFaction == "A")
  ) and rawFaction or Str(rawFaction, ""):upper():sub(1, 1)
  if (faction ~= "H" and faction ~= "A") or faction ~= OS.PlayerFaction() then
    return false
  end

  local dest, destKey = OS.Places.Normalize(data.dest)
  if dest == "" then
    return false
  end

  local rawWire = data.destWire
  if rawWire == nil then
    rawWire = data.dest
  end
  local destWire = (not IsSecret(rawWire) and rawWire == dest and #dest <= 32)
    and dest
    or Sanitize(rawWire, 32)

  local state = data.state
  if type(state) ~= "string" or IsSecret(state) or (not ACTIVE_STATES[state] and state ~= "offline") then
    state = Str(state, "open"):lower()
    if not ACTIVE_STATES[state] and state ~= "offline" then
      state = "open"
    end
  end

  local bucket = sightings[adapterId]
  if not bucket then
    bucket = {}
    sightings[adapterId] = bucket
    sightingCounts[adapterId] = 0
  end
  if state == "offline" then
    removeSighting(adapterId, driverKey)
    return true
  end

  local now = OS.Now()
  local ts = min(Num(data.ts, now), now)
  local mapID, x, y = sanitizeCoords(data)
  local price = clampInt(data.price, 999999999)
  local seats = clampSeats(data.seats)
  local queue = clampInt(data.queue, 99)
  local note = Sanitize(data.note, 64)

  if adapterId == "sumunion" and data.driverLevel ~= nil and floor(Num(data.driverLevel, 0)) < 20 then
    return false
  end

  local isNative = adapterId == "native"
  local isWarlock = isNative and Str(data.driverClass, "") == "WARLOCK"
  local driverLevel = isWarlock and clampInt(data.driverLevel, 80) or 0
  local quickRide = isWarlock and safeEq(data.quickRide, true) and driverLevel >= 20
  local readOnly = safeEq(data.readOnly, true) or not not adapterReadOnly
  local altKey = OS.AltRealmlessKey(driverKey)
  local existing = bucket[driverKey]
  local mageScroll = isNative and safeEq(data.mageScroll, true)
  local magePrice = mageScroll and clampInt(data.magePrice, 999999999) or 0
  local warlockOpen = not safeEq(data.warlockOpen, false)
  local resting = isNative and safeEq(data.resting, true)

  -- Heartbeat fast-path: refresh timestamp in place when no visible field or
  -- cross-adapter merge winner changes, avoiding unnecessary UI refreshes.
  if
    existing
    and existing.name == dispName
    and existing.rawName == rawName
    and existing.dest == dest
    and existing.destKey == destKey
    and existing.destWire == destWire
    and existing.mapID == mapID
    and existing.x == x
    and existing.y == y
    and existing.price == price
    and existing.state == state
    and existing.seats == seats
    and existing.queue == queue
    and existing.faction == faction
    and existing.note == note
    and existing.quickRide == quickRide
    and existing.driverLevel == driverLevel
    and existing.readOnly == readOnly
    and existing.mageScroll == mageScroll
    and existing.magePrice == magePrice
    and existing.warlockOpen == warlockOpen
    and existing.resting == resting
  then
    local prevTs = Num(existing.ts, 0)
    local canSkipEmit = true
    if ts < prevTs then
      canSkipEmit = false
    else
      for otherId, otherBucket in pairs(sightings) do
        local peer = otherId ~= adapterId
          and Host.IsEnabled(otherId)
          and (otherBucket[driverKey] or altKey and otherBucket[altKey])
        if peer then
          if readOnly then
            if not peer.readOnly then
              if peer.note == "" and note ~= "" then
                canSkipEmit = false
                break
              end
            elseif prevTs <= Num(peer.ts, 0) then
              canSkipEmit = false
              break
            end
          elseif not peer.readOnly then
            local peerTs = Num(peer.ts, 0)
            if
              ts > prevTs
              and prevTs <= peerTs
              and (ts > peerTs or (ts == peerTs and adapterPriority(adapterId) > adapterPriority(otherId)))
            then
              canSkipEmit = false
              break
            end
          end
        end
      end
    end
    existing.ts = ts
    if canSkipEmit then
      return true
    end
    bumpVersion()
    if not isDriverBlocked(driverKey) then
      emitDriversChanged()
    end
    return true
  end

  -- Enforce per-adapter sighting cap (250) by evicting the oldest entry.
  if existing == nil then
    if altKey and bucket[altKey] ~= nil then
      bucket[altKey] = nil
      decrementCount(adapterId)
    end
    local count = sightingCounts[adapterId] or 0
    if count >= 250 then
      local oldestKey, oldestTs
      for key, entry in pairs(bucket) do
        local entryTs = entry.ts or 0
        if not oldestTs or entryTs < oldestTs then
          oldestTs = entryTs
          oldestKey = key
        end
      end
      if oldestKey then
        bucket[oldestKey] = nil
        count = count - 1
      end
    end
    sightingCounts[adapterId] = count + 1
  end

  bucket[driverKey] = {
    adapterId = adapterId,
    key = driverKey,
    name = dispName,
    rawName = rawName,
    dest = dest,
    destKey = destKey,
    destWire = destWire,
    mapID = mapID,
    x = x,
    y = y,
    price = price,
    state = state,
    seats = seats,
    queue = queue,
    faction = faction,
    note = note,
    quickRide = quickRide,
    driverLevel = driverLevel,
    readOnly = readOnly,
    mageScroll = mageScroll,
    magePrice = magePrice,
    warlockOpen = warlockOpen,
    resting = resting,
    ts = ts,
  }
  bumpVersion()
  if not isDriverBlocked(driverKey) then
    emitDriversChanged()
  end
  return true
end

function Host.RemoveDriver(adapterId, name)
  local adapter = Host.Get(adapterId)
  if adapter then
    removeSighting(adapter.id, Key(name))
  end
end

local maybePrune
do
  local isPruning = nil
  local lastPrunedAt = -2
  local deferEmitQueued = nil

  local function flushDeferredEmit()
    deferEmitQueued = nil
    emitDriversChanged()
  end

  local function deferEmit()
    if not deferEmitQueued then
      deferEmitQueued = 1
      OS.After(0, flushDeferredEmit)
    end
  end

  function Host.Prune(shouldDefer)
    if isPruning then
      return
    end
    isPruning = 1
    local now = OS.Now()
    local removedAny = false
    lastPrunedAt = now

    for adapterId, bucket in pairs(sightings) do
      if (sightingCounts[adapterId] or 0) > 0 then
        local ttl = getAdapterTtl(adapterId, adapters[adapterId])
        for key, entry in pairs(bucket) do
          if now - (entry.ts or 0) > ttl then
            bucket[key] = nil
            decrementCount(adapterId)
            removedAny = true
          end
        end
      end
    end

    if removedAny then
      bumpVersion()
    end
    isPruning = nil
    if removedAny then
      if shouldDefer then
        deferEmit()
      else
        emitDriversChanged()
      end
    end
  end

  function maybePrune(now)
    if not isPruning and (now - lastPrunedAt >= 2 or now < lastPrunedAt) then
      Host.Prune(true)
    end
  end
end

function Host.ClearAdapterSightings(adapterId)
  adapterId = type(adapterId) == "string" and adapterId:lower() or nil
  local bucket = adapterId and sightings[adapterId]
  if not bucket then
    return false
  end
  local hadRows = next(bucket) ~= nil
  sightings[adapterId] = {}
  sightingCounts[adapterId] = 0
  if hadRows then
    bumpVersion()
    emitDriversChanged()
  end
  return hadRows
end

function Host.ClearSightings()
  for adapterId in pairs(sightings) do
    sightings[adapterId] = {}
    sightingCounts[adapterId] = 0
  end
  bumpVersion()
  emitDriversChanged()
end

function Host.GetSightingCount(adapterId)
  local bucket = type(adapterId) == "string" and (sightings[adapterId] or sightings[adapterId:lower()]) or nil
  if not bucket then
    return 0
  end
  local faction = OS.PlayerFaction()
  local count = 0
  local hasBlk = hasBlocklist()
  for key, entry in pairs(bucket) do
    if entry and entry.faction == faction and (not hasBlk or not isDriverBlocked(key)) then
      count = count + 1
    end
  end
  return count
end

-- ==== Driver Queries & Merging ====

function Host.HasStructuredDriver(name)
  local driverKey = Key(name)
  if driverKey == "" or isDriverBlocked(driverKey) then
    return false
  end
  local altKey = OS.AltRealmlessKey(driverKey)
  local now = OS.Now()
  local faction = OS.PlayerFaction()
  for adapterId, bucket in pairs(sightings) do
    local adapter = adapters[adapterId]
    if adapter and not adapter.readOnly and Host.IsEnabled(adapterId) then
      local entry = bucket[driverKey] or (altKey and bucket[altKey])
      if entry and entry.faction == faction and (now - Num(entry.ts, 0)) <= getAdapterTtl(adapterId, adapter) then
        return true
      end
    end
  end
  return false
end

function Host.HasOpenDriverFor(dest)
  local _, normTarget = OS.Places.Normalize(dest)
  if normTarget == "" then
    return false
  end
  local now = OS.Now()
  local selfKey = Key(OS.PlayerName())
  local faction = OS.PlayerFaction()
  local hasSpaceInSelf = selfKey:find(" ", 1, true)
  local hasBlk = hasBlocklist()
  local goesToCache = nil

  for adapterId, bucket in pairs(sightings) do
    local adapter = adapters[adapterId]
    if adapter and not adapter.readOnly and Host.IsEnabled(adapterId) and (sightingCounts[adapterId] or 0) > 0 then
      local ttl = getAdapterTtl(adapterId, adapter)
      for driverKey, cand in pairs(bucket) do
        if
          cand.state == "open"
          and not cand.readOnly
          and cand.warlockOpen ~= false
          and cand.faction == faction
          and driverKey ~= selfKey
        then
          if now - (cand.ts or 0) <= ttl and (cand.seats == nil or Num(cand.seats, 1) > 0) then
            local candDestKey = cand.destKey
            if not candDestKey or candDestKey == "" then
              _, candDestKey = OS.Places.Normalize(cand.dest)
            else
              candDestKey = candDestKey:lower()
            end
            local destMatch = candDestKey == normTarget
            if not destMatch then
              goesToCache = goesToCache or {}
              local candDest = cand.dest or ""
              destMatch = goesToCache[candDest]
              if destMatch == nil then
                destMatch = not not OS.Places.GoesTo(candDest, dest)
                goesToCache[candDest] = destMatch
              end
            end

            if destMatch and not (hasSpaceInSelf and OS.IsSelf(cand.rawName or driverKey)) and not (hasBlk and isDriverBlocked(driverKey)) then
              local shadowed = false
              local altKey = OS.AltRealmlessKey(driverKey)
              for otherId, otherBucket in pairs(sightings) do
                local otherAdapter = otherId ~= adapterId and adapters[otherId]
                local peer = otherAdapter
                  and not otherAdapter.readOnly
                  and Host.IsEnabled(otherId)
                  and (otherBucket[driverKey] or altKey and otherBucket[altKey])
                if peer and peer.faction == faction and now - (peer.ts or 0) <= getAdapterTtl(otherId, otherAdapter) then
                  local peerShadows = false
                  if
                    (cand.seats == nil and peer.seats ~= nil and Num(peer.seats, 1) <= 0)
                    or (adapterId ~= "native" and otherId == "native" and peer.warlockOpen == false)
                  then
                    local peerDestKey = peer.destKey
                    if not peerDestKey or peerDestKey == "" then
                      _, peerDestKey = OS.Places.Normalize(peer.dest)
                    else
                      peerDestKey = peerDestKey:lower()
                    end
                    peerShadows = peerDestKey == candDestKey
                  end
                  if not peerShadows and OS.FairSort.ShouldReplace(cand, peer) then
                    -- Protect an open native sighting from being shadowed by a non-open third-party sighting.
                    local nativeBucket = adapterId ~= "native"
                      and otherId ~= "native"
                      and peer.state ~= "open"
                      and Host.IsEnabled("native")
                      and sightings["native"]
                    local nativeEntry = nativeBucket
                      and not adapters["native"].readOnly
                      and (nativeBucket[driverKey] or altKey and nativeBucket[altKey])
                    peerShadows = not (
                      nativeEntry
                      and nativeEntry.state == "open"
                      and not nativeEntry.readOnly
                      and nativeEntry.faction == faction
                      and now - (nativeEntry.ts or 0) <= getAdapterTtl("native")
                    )
                  end
                  if peerShadows then
                    shadowed = true
                    break
                  end
                end
              end
              if not shadowed then
                return true
              end
            end
          end
        end
      end
    end
  end
  return false
end

local function getMergedDrivers(faction)
  if mergedCache and mergedCache.version == driversVersion and mergedCache.faction == faction then
    return mergedCache.list
  end
  local enabledSightings = {}
  for adapterId, bucket in pairs(sightings) do
    if Host.IsEnabled(adapterId) then
      enabledSightings[adapterId] = bucket
    end
  end
  local merged = OS.FairSort.Merge(enabledSightings, faction)
  mergedCache = { version = driversVersion, faction = faction, list = merged }
  return merged
end

-- Always route through getMergedDrivers so cold and warm counts stay identical.
function Host.CountOpenDrivers()
  maybePrune(OS.Now())
  local merged = getMergedDrivers(OS.PlayerFaction())
  local hasBlk = hasBlocklist()
  local count = 0
  for idx = 1, #merged do
    local entry = merged[idx]
    if entry.state == "open" and (not hasBlk or not isDriverBlocked(entry.key)) then
      count = count + 1
    end
  end
  return count
end

do
  local sortOpts = {}

  local function nextLetDownExpiry(letDown, epoch)
    if not safeTable(letDown) then
      return nil
    end
    local earliest
    for _, tsVal in pairs(letDown) do
      local parsed = OptNum(tsVal)
      if parsed and parsed > 0 then
        local expiresAt = parsed + 86401
        if expiresAt > epoch and (not earliest or expiresAt < earliest) then
          earliest = expiresAt
        end
      end
    end
    return earliest
  end

  function Host.GetDrivers(destArg, includeAllArg, objectiveArg)
    maybePrune(OS.Now())
    local wantDest = Str(destArg, "")
    local incHidden = not IsSecret(includeAllArg) and not not includeAllArg
    local obj = not IsSecret(objectiveArg) and objectiveArg and (objectiveArg == "mage" and "mage" or true) or nil
    local faction = OS.PlayerFaction()
    local epoch = OS.Epoch()
    local hour = floor(epoch / 3600)
    local isDefaultRider = (not obj and wantDest == "" and not incHidden)

    local cached = obj and objectiveCache or (isDefaultRider and riderCacheDefault or riderCacheFiltered)
    if
      cached
      and cached.version == driversVersion
      and cached.faction == faction
      and cached.hour == hour
      and (isDefaultRider or (cached.wanted == wantDest and cached.incHidden == incHidden and cached.obj == obj))
      and (cached.nextLetDownExp == nil or epoch < cached.nextLetDownExp)
    then
      return cached.list
    end

    local merged = getMergedDrivers(faction)
    local hideBlocked = not incHidden and hasBlocklist()
    local wantKey = ""
    local isMageObj = obj == "mage"
    if wantDest ~= "" then
      _, wantKey = OS.Places.Normalize(wantDest)
    end

    local filtered = merged
    if wantDest ~= "" or hideBlocked or isMageObj then
      filtered = {}
      for idx = 1, #merged do
        local entry = merged[idx]
        if
          (not isMageObj or entry.mageScroll == true)
          and (not hideBlocked or not isDriverBlocked(entry.key))
          and (wantDest == "" or (wantKey ~= "" and entry.destKey == wantKey) or OS.Places.GoesTo(entry.dest, wantDest))
        then
          filtered[#filtered + 1] = entry
        end
      end
    end

    -- Objective queries (e.g. competition modal) strip personal favs/letDown and
    -- isolate priceField so rider preferences never leak across cache slots.
    if obj then
      sortOpts.favs = EMPTY
      sortOpts.letDown = EMPTY
      sortOpts.priceField = isMageObj and "magePrice" or nil
    else
      local riderDb = OS.db and OS.db.rider
      riderDb = safeTable(riderDb) and riderDb
      local favs = riderDb and riderDb.favs
      local letDown = riderDb and riderDb.letDown
      sortOpts.favs = safeTable(favs) and favs or EMPTY
      sortOpts.letDown = safeTable(letDown) and letDown or EMPTY
      sortOpts.priceField = nil
    end
    sortOpts.hour = hour
    sortOpts.epoch = epoch
    sortOpts.dest = wantDest

    local sorted = OS.FairSort.Sort(filtered, sortOpts)
    local record = {
      version = driversVersion,
      faction = faction,
      hour = hour,
      nextLetDownExp = not obj and nextLetDownExpiry(sortOpts.letDown, epoch) or nil,
      list = sorted,
    }
    if obj then
      record.wanted = wantDest
      record.incHidden = incHidden
      record.obj = obj
      objectiveCache = record
    elseif isDefaultRider then
      riderCacheDefault = record
    else
      record.wanted = wantDest
      record.incHidden = incHidden
      riderCacheFiltered = record
    end
    return sorted
  end
end

-- ==== Shift, Bounty & Ping Broadcasts ====

do
  local lastPingAt = -20

  local function adaptOk(ok, sent, detail)
    return ok and sent and (detail == nil or detail == "test_mode" or (type(detail) == "number" and detail > 0))
  end

  local function broadcastAdapters(method, ...)
    local sentCount = 0
    for idx = 1, #adapterOrder do
      local adapter = adapters[adapterOrder[idx]]
      if adapter and Host.IsEnabled(adapter.id) and not adapter.readOnly and isFunc(adapter[method]) and adaptOk(pcall(adapter[method], adapter, ...)) then
        sentCount = sentCount + 1
      end
    end
    return sentCount
  end

  function Host.BroadcastShift(shift)
    if OS.IsTestMode() then
      return 0
    end
    scheduleHeartbeat(OS.Now())
    if OS.ChannelOutbox and isFunc(OS.ChannelOutbox.DropShiftBeacons) then
      OS.ChannelOutbox.DropShiftBeacons()
    end
    if OS.IsRestricted() then
      deferredBroadcast = true
      deferredClose = nil
      return 0
    end
    deferredBroadcast = false
    deferredClose = nil
    return broadcastAdapters("BroadcastShift", shift)
  end

  function Host.CloseShift(shift)
    if OS.IsTestMode() then
      return
    end
    if OS.ChannelOutbox and isFunc(OS.ChannelOutbox.DropShiftBeacons) then
      OS.ChannelOutbox.DropShiftBeacons()
    end
    deferredBroadcast = false
    if OS.IsRestricted() then
      deferredClose = shift or {}
      return
    end
    deferredClose = nil
    broadcastAdapters("CloseShift", shift)
  end

  function Host.ClearCombatDeferred()
    deferredBroadcast = false
    deferredClose = nil
    deferredDisableClose = {}
  end

  function Host.HasCombatDeferred()
    return deferredClose ~= nil
      or deferredBroadcast == true
      or next(deferredDisableClose) ~= nil
      or (OS.Driver and isFunc(OS.Driver.HasPendingDeclines) and OS.Driver.HasPendingDeclines() or false)
  end

  function Host.BroadcastBounty(place, copper, minsLeft)
    local cleanPlace = Sanitize(place, 32)
    if cleanPlace == "" then
      return 0, "invalid_place"
    end
    return broadcastAdapters(
      "BroadcastBounty",
      cleanPlace,
      min(500000, max(0, floor(Num(copper, 0)))),
      max(1, min(60, floor(Num(minsLeft, 30))))
    )
  end

  function Host.PingCooldownRemaining()
    local rem = 20 - (OS.Now() - lastPingAt)
    return rem <= 0 and 0 or math.ceil(rem)
  end

  function Host.PingAll(force)
    local now = OS.Now()
    if not force and (now - lastPingAt) < 20 then
      return 0, math.ceil(20 - (now - lastPingAt))
    end
    local sent = broadcastAdapters("Ping")
    if sent > 0 then
      lastPingAt = now
    end
    return sent, 0
  end
end

-- ==== Connection Health & Fix Backend ====

do
  local function makeFix(label, kind, target)
    return { label = label, kind = kind, target = target }
  end

  local function formatAgo(secs)
    secs = max(1, floor(Num(secs, 0)))
    if secs < 60 then
      return secs .. "s"
    end
    if secs < 3600 then
      return floor(secs / 60) .. "m"
    end
    return floor(secs / 3600) .. "h"
  end

  local function getReachFacts(adapter)
    return adapter and isFunc(adapter.ReachFacts) and adapter.ReachFacts()
  end

  local function reachFactsOrDefault(adapter, enabled, defaultChannel)
    local facts = getReachFacts(adapter) or {
      enabled = enabled,
      channel = defaultChannel,
      joined = false,
      locked = false,
      needsManualJoin = false,
      lastOwnEchoAt = 0,
      lastOtherHeardAt = 0,
    }
    return facts, Str(facts.channel, "") ~= "" and facts.channel or defaultChannel
  end

  local function makeJoinFix(channel)
    return makeFix("Join", "join", channel)
  end

  local function makeEnableFix(target)
    return makeFix("Enable", "enable_nets", target)
  end

  local function safeWowBool(fn, arg)
    if not isFunc(fn) then
      return false
    end
    local ok, res
    if arg ~= nil then
      ok, res = pcall(fn, arg)
    else
      ok, res = pcall(fn)
    end
    return not not (ok and not IsSecret(res) and res)
  end

  function Host.ConnectionHealth()
    local now = OS.Now()
    local isTest = OS.IsTestMode()
    maybePrune(now)

    local nativeAd = Host.Get("native")
    local wuberAd = Host.Get("wuber")
    local wyftAd = Host.Get("wyft")
    local unionAd = Host.Get("sumunion")

    local nativeOn = Host.IsEnabled("native")
    local wuberOn = Host.IsEnabled("wuber")
    local wyftOn = Host.IsEnabled("wyft")
    local unionOn = Host.IsEnabled("sumunion")

    local faction = OS.PlayerFaction()
    local fSuffix = faction == "A" and "A" or "H"
    local nativeDef = "OpenSummon" .. fSuffix
    local wuberDef = "WuberRide" .. fSuffix
    local wyftDef = "WyftRide" .. fSuffix
    local unionDef = "SummonersUnion"

    local nativeFacts, nativeCh = reachFactsOrDefault(nativeAd, nativeOn, nativeDef)
    local wuberFacts, wuberCh = reachFactsOrDefault(wuberAd, wuberOn, wuberDef)
    local wyftFacts, wyftCh = reachFactsOrDefault(wyftAd, wyftOn, wyftDef)
    local unionFacts, unionCh = reachFactsOrDefault(unionAd, unionOn, unionDef)

    local anyEnabled = nativeOn or wuberOn or wyftOn or unionOn
    local structuredCount = 0
    local merged = getMergedDrivers(faction)
    local hasBlk = hasBlocklist()
    for idx = 1, #merged do
      local drv = merged[idx]
      if not drv.readOnly and (not hasBlk or not isDriverBlocked(drv.key)) then
        structuredCount = structuredCount + 1
      end
    end

    local drvMod = OS.Driver
    local isBroadcasting = drvMod and isFunc(drvMod.IsBroadcasting) and drvMod.IsBroadcasting() or false
    local lastRiderAskAt = drvMod and Num(drvMod.lastRiderAskAt, 0) or 0
    local broadcastHealthy = false
    local rows = {}

    local function addRow(label, value, level, fix, adapterId)
      rows[#rows + 1] = {
        label = label,
        value = value,
        level = level,
        fix = fix,
        adapterId = adapterId,
      }
    end

    if not anyEnabled then
      addRow("Networks", "All OFF", "error", makeEnableFix("all"))
    else
      local activeNames = {}
      if nativeOn then
        activeNames[#activeNames + 1] = "OPENSUM"
      end
      if wuberOn then
        activeNames[#activeNames + 1] = "Wuber"
      end
      if wyftOn then
        activeNames[#activeNames + 1] = "Wyft"
      end
      if unionOn then
        activeNames[#activeNames + 1] = "Union"
      end
      addRow("Networks", #activeNames == 1 and (activeNames[1] .. " only") or table.concat(activeNames, " + "), "ok")
    end

    local slotStats = OS.GetChannelSlotStats()
    local capHit = (nativeOn and nativeFacts.channelCapHit)
      or (wuberOn and wuberFacts.channelCapHit)
      or (wyftOn and wyftFacts.channelCapHit)
      or (unionOn and unionFacts.channelCapHit)
      or (
        slotStats
        and slotStats.count
        and slotStats.cap
        and slotStats.count >= slotStats.cap
        and (
          (nativeOn and not nativeFacts.joined)
          or (wuberOn and not wuberFacts.joined)
          or (wyftOn and not wyftFacts.joined)
          or (unionOn and not unionFacts.joined)
        )
      )
    if not isTest and capHit then
      addRow(
        "Channels full",
        (slotStats and slotStats.count and slotStats.cap)
          and (slotStats.count .. "/" .. slotStats.cap .. " (leave a channel)")
          or "Limit reached (leave a channel)",
        "error"
      )
    end

    local drvDb = (OS.db and OS.db.driver) or EMPTY
    local warlockBroadcastActive = not isBroadcasting
      or ((drvDb.warlockEnabled ~= false) and (not isFunc(OS.IsQuickRideEligible) or OS.IsQuickRideEligible()))
    local mageOnlyBroadcast = isBroadcasting and not warlockBroadcastActive

    if not nativeOn then
      addRow("OpenSummons ch", "Disabled", (not mageOnlyBroadcast and anyEnabled) and "ok" or "error", makeEnableFix("native"), "native")
    elseif isTest then
      addRow("OpenSummons ch", nativeCh .. " (test)", "ok", nil, "native")
    elseif nativeFacts.joined and not nativeCh:lower():find("^opensummon[ah]$") then
      addRow("OpenSummons ch", nativeCh .. " (alt slot)", "loading", makeFix("Return", "join", nativeDef), "native")
    elseif nativeFacts.joined then
      addRow("OpenSummons ch", nativeCh .. (nativeFacts.locked and " (live)" or ""), "ok", nil, "native")
    elseif nativeFacts.loginDeferred then
      addRow("OpenSummons ch", "Joining " .. nativeCh .. "...", "loading", makeJoinFix(nativeCh), "native")
    elseif nativeFacts.needsManualJoin then
      addRow("OpenSummons ch", "Join " .. nativeCh, "error", makeJoinFix(nativeCh), "native")
    else
      addRow(
        "OpenSummons ch",
        nativeFacts.refusedReason and OS.RefusalText(nativeFacts.refusedReason) or ("Not on " .. nativeCh),
        "error",
        makeJoinFix(nativeCh),
        "native"
      )
    end

    local function addBridgeRow(title, id, isOn, chanName, facts)
      local rowLabel = title .. " channel"
      if not isOn then
        addRow(rowLabel, "Disabled", anyEnabled and "ok" or "error", makeEnableFix(id), id)
      elseif isTest then
        addRow(rowLabel, chanName .. " (test)", "ok", nil, id)
      elseif facts.joined and facts.locked then
        addRow(rowLabel, chanName .. " (live)", "ok", nil, id)
      elseif facts.addonConflict or facts.wuberConflict or facts.wyftConflict then
        addRow(rowLabel, "Disable " .. title .. " addon & /reload", "error", nil, id)
      elseif facts.needsManualJoin then
        addRow(rowLabel, "Join " .. chanName, "error", makeJoinFix(chanName), id)
      elseif facts.joined then
        addRow(rowLabel, chanName .. " (checking)", "loading", nil, id)
      else
        addRow(rowLabel, "Joining " .. chanName .. "...", "loading", makeJoinFix(chanName), id)
      end
    end

    addBridgeRow("Wuber", "wuber", wuberOn, wuberCh, wuberFacts)
    if wyftAd then
      addBridgeRow("Wyft", "wyft", wyftOn, wyftCh, wyftFacts)
    end

    if unionAd then
      if not unionOn then
        addRow("Union channel", "Disabled", anyEnabled and "ok" or "error", makeEnableFix("sumunion"), "sumunion")
      elseif isTest then
        addRow("Union channel", unionCh .. " (test)", "ok", nil, "sumunion")
      elseif unionFacts.tsuConflict then
        addRow("Union channel", "TSU active (/su summons off)", "loading", nil, "sumunion")
      elseif unionFacts.joined then
        addRow("Union channel", unionCh, "ok", nil, "sumunion")
      elseif unionFacts.loginDeferred then
        addRow("Union channel", "Joining " .. unionCh .. "...", "loading", makeJoinFix(unionCh), "sumunion")
      elseif unionFacts.needsManualJoin then
        addRow("Union channel", "Join " .. unionCh, unionFacts.tsuLoaded and "loading" or "error", makeJoinFix(unionCh), "sumunion")
      else
        addRow(
          "Union channel",
          unionFacts.refusedReason and OS.RefusalText(unionFacts.refusedReason) or ("Not on " .. unionCh),
          unionFacts.tsuLoaded and "loading" or "error",
          makeJoinFix(unionCh),
          "sumunion"
        )
      end
    end

    local function latestReachTs(field)
      if mageOnlyBroadcast then
        return nativeOn and Num(nativeFacts[field], 0) or 0
      end
      return max(
        nativeOn and Num(nativeFacts[field], 0) or 0,
        wuberOn and Num(wuberFacts[field], 0) or 0,
        wyftOn and Num(wyftFacts[field], 0) or 0,
        unionOn and Num(unionFacts[field], 0) or 0
      )
    end

    local lastEchoAt = latestReachTs("lastOwnEchoAt")
    local lastOtherAt = latestReachTs("lastOtherHeardAt")
    local hasRecentEcho = lastEchoAt > 0 and (now - lastEchoAt) <= 600
    local hasRecentOther = lastOtherAt > 0 and (now - lastOtherAt) <= 300
    local hasRecentAsk = isBroadcasting and lastRiderAskAt > 0 and (now - lastRiderAskAt) <= 900

    if isTest then
      addRow("Peers & drivers", structuredCount .. (structuredCount == 1 and " test driver" or " test drivers"), "ok")
    elseif not anyEnabled then
      addRow("Peers & drivers", "Networks off", "error", makeEnableFix("all"))
    elseif structuredCount > 0 or hasRecentOther or hasRecentAsk then
      local val
      if structuredCount > 0 then
        val = structuredCount .. (structuredCount == 1 and " driver seen" or " drivers seen")
      elseif hasRecentOther then
        val = "Peers " .. floor(now - lastOtherAt) .. "s ago"
      else
        val = "Rider heard"
      end
      addRow("Peers & drivers", val, "ok")
    elseif
      (wuberOn and wuberFacts.needsManualJoin)
      or (wyftOn and wyftFacts.needsManualJoin)
      or (unionOn and unionFacts.needsManualJoin and not unionFacts.tsuLoaded)
    then
      local anyJoined = (nativeOn and nativeFacts.joined)
        or (wuberOn and wuberFacts.joined)
        or (wyftOn and wyftFacts.joined)
        or (unionOn and unionFacts.joined)
      if not anyJoined then
        local targetCh = (wuberOn and wuberFacts.needsManualJoin and wuberCh)
          or (wyftOn and wyftFacts.needsManualJoin and wyftCh)
          or unionCh
        addRow("Peers & drivers", "Manual join needed", "error", makeJoinFix(targetCh))
      else
        addRow("Peers & drivers", hasRecentEcho and "Echo ok, listening..." or "Waiting for peers...", "loading")
      end
    else
      addRow("Peers & drivers", hasRecentEcho and "Echo ok, listening..." or "Waiting for peers...", "loading")
    end

    if isBroadcasting then
      local shiftPrice = max(0, floor(Num(drvDb.price, 0)))
      local openSeats = (drvMod and isFunc(drvMod.ComputeSeats)) and drvMod.ComputeSeats() or floor(Num(drvDb.seats, 0))
      if drvMod.pauseReason == "not_resting" or (mageOnlyBroadcast and drvMod.state == "open" and isFunc(OS.PlayerIsResting) and not OS.PlayerIsResting()) then
        addRow("Listed for riders", "Not resting", "loading")
      elseif drvMod.state == "paused" then
        addRow(
          "Listed for riders",
          "Paused" .. (drvMod.pauseReason and (" (" .. drvMod.pauseReason .. ")") or ""),
          "loading",
          makeFix("Resume", "resume_shift", "resume")
        )
      else
        addRow("Listed for riders", "Open", "ok")
      end

      if openSeats <= 0 then
        addRow("Seats riders see", "0 (Group full)", "error", makeFix("Settings", "open_settings", "settings"))
      else
        addRow("Seats riders see", tostring(openSeats) .. " open", "ok")
      end

      if not warlockBroadcastActive then
        local magePrice = max(0, floor(Num(drvDb.mageScrollPrice, 0)))
        addRow(
          "Shift price",
          "MageSS only (" .. (magePrice == 0 and "FREE" or OS.FormatMoney(magePrice)) .. ", OPENSUM)",
          "ok"
        )
      elseif wuberOn and not wuberFacts.wuberConflict then
        if shiftPrice == 0 and drvDb.acceptQuickRides == true then
          addRow("Shift price", "Free Quick Ride (OPENSUM)", "ok")
        elseif shiftPrice < 10000 then
          addRow("Wuber min price", OS.FormatMoney(shiftPrice) .. " (< 1g)", "error", makeFix("Set 1g", "price1g", "10000"))
        else
          addRow("Shift price", OS.FormatMoney(shiftPrice) .. " (ok)", "ok")
        end
      end

      local function findRecentChannel(field, maxAge)
        local tsVal
        if not mageOnlyBroadcast then
          if wuberOn then
            tsVal = Num(wuberFacts[field], 0)
            if tsVal > 0 and now - tsVal <= maxAge then
              return wuberCh, tsVal
            end
          end
          if wyftOn then
            tsVal = Num(wyftFacts[field], 0)
            if tsVal > 0 and now - tsVal <= maxAge then
              return wyftCh, tsVal
            end
          end
        end
        if nativeOn then
          tsVal = Num(nativeFacts[field], 0)
          if tsVal > 0 and now - tsVal <= maxAge then
            return nativeCh, tsVal
          end
        end
        if not mageOnlyBroadcast and unionOn then
          tsVal = Num(unionFacts[field], 0)
          if tsVal > 0 and now - tsVal <= maxAge then
            return unionCh, tsVal
          end
        end
      end

      local echoCh = isTest and (wuberOn and wuberCh or (wyftOn and wyftCh or (nativeOn and nativeCh or unionCh)))
        or findRecentChannel("lastOwnEchoAt", 600)
      addRow(
        "Your messages",
        isTest and ("on " .. echoCh .. " (test)") or (echoCh and ("on " .. echoCh) or "no answer"),
        echoCh and "ok" or "loading"
      )

      local peerCh, peerTs
      if not isTest then
        peerCh, peerTs = findRecentChannel("lastOtherHeardAt", 300)
      end
      addRow(
        "Other peers on ch",
        isTest and "active (test)"
          or (peerCh and (formatAgo(now - peerTs) .. " ago, " .. peerCh)
            or (lastOtherAt > 0 and (formatAgo(now - lastOtherAt) .. " ago") or "not yet this shift")),
        (isTest or peerCh) and "ok" or "loading"
      )

      if isTest then
        addRow("A rider asked you", "active (test)", "ok")
      elseif lastRiderAskAt > 0 then
        addRow("A rider asked you", formatAgo(now - lastRiderAskAt) .. " ago", (now - lastRiderAskAt) <= 900 and "ok" or "loading")
      else
        addRow("A rider asked you", "not yet this shift", "loading")
      end

      broadcastHealthy = isTest or (hasRecentEcho and (hasRecentOther or hasRecentAsk))
      if
        not isTest
        and (safeWowBool(IsInGroup) or safeWowBool(IsInRaid))
        and not (safeWowBool(UnitIsGroupLeader, "player") or safeWowBool(UnitIsGroupAssistant, "player"))
      then
        addRow("Not party leader", "Cannot invite riders", "loading")
      end
    end

    local overallLevel = "ok"
    local summary = isTest and "Test Mode (sandbox)" or "Connected"
    local hasGlobalErr = false
    local adapterErrCount = 0
    local primaryFix, firstErr, firstLoading

    for idx = 1, #rows do
      local row = rows[idx]
      if row.level == "error" then
        if not firstErr then
          firstErr = row
        end
        if row.adapterId then
          adapterErrCount = adapterErrCount + 1
        else
          hasGlobalErr = true
        end
        if not primaryFix and row.fix then
          primaryFix = row.fix
        end
      elseif row.level == "loading" and not firstLoading and not (broadcastHealthy and (row.label == "Other peers on ch" or row.label == "A rider asked you")) then
        firstLoading = row
      end
    end

    if firstErr then
      local hasWorkingNet = not hasGlobalErr
        and adapterErrCount > 0
        and (
          (nativeOn and nativeFacts.joined)
          or (wuberOn and wuberFacts.joined and wuberFacts.locked)
          or (wyftOn and wyftFacts.joined and wyftFacts.locked)
          or (unionOn and unionFacts.joined)
        )
      overallLevel = hasWorkingNet and "loading" or "error"
      summary = firstErr.label .. ": " .. firstErr.value
    elseif firstLoading then
      overallLevel = "loading"
      summary = firstLoading.label .. ": " .. firstLoading.value
      for idx = 1, #rows do
        if rows[idx].level == "loading" and rows[idx].fix then
          primaryFix = rows[idx].fix
          break
        end
      end
    end

    return {
      level = overallLevel,
      summary = summary,
      rows = rows,
      primaryFix = primaryFix,
    }
  end

  function Host.RunFix(fix)
    if type(fix) ~= "table" or type(fix.kind) ~= "string" then
      return false, "invalid_fix"
    end
    local kind = fix.kind:lower()
    local target = Str(fix.target, "")
    local isTest = OS.IsTestMode()
    local printMsg = OS.Print

    local function okResult()
      return true, isTest and "test_mode" or nil
    end

    if kind == "join" then
      local chan = Sanitize(target, 48)
      if chan == "" then
        return false, "invalid_target"
      end
      local inInstance, instType
      if isFunc(OS.PlayerInInstance) then
        inInstance, instType = OS.PlayerInInstance()
      end
      if OS.IsRestricted() then
        printMsg("Cannot join channel during combat. Type /join " .. chan .. " after combat.")
        return false, "combat"
      end
      if isTest then
        printMsg("[Test Mode] Simulated /join " .. chan .. ".")
        return true, "test_mode"
      end
      if inInstance and (instType == "pvp" or instType == "arena") then
        printMsg("Cannot join channel in PvP or Arena. Type /join " .. chan .. " after leaving.")
        emitNetworksChanged()
        return false, "restricted"
      end

      local nativeAd = Host.Get("native")
      local wuberAd = Host.Get("wuber")
      local wyftAd = Host.Get("wyft")
      local unionAd = Host.Get("sumunion")
      local nativeFacts = getReachFacts(nativeAd)
      local wuberFacts = getReachFacts(wuberAd)
      local wyftFacts = getReachFacts(wyftAd)
      local unionFacts = getReachFacts(unionAd)

      local anySettled = (nativeFacts and nativeFacts.loginSettled)
        or (wuberFacts and wuberFacts.loginSettled)
        or (wyftFacts and wyftFacts.loginSettled)
        or (unionFacts and unionFacts.loginSettled)
      if
        (nativeFacts and nativeFacts.loginDeferred)
        or (wuberFacts and wuberFacts.loginDeferred)
        or (wyftFacts and wyftFacts.loginDeferred)
        or (unionFacts and unionFacts.loginDeferred)
        or (not anySettled and not (OS.AreServerChannelsReady and OS.AreServerChannelsReady()))
      then
        printMsg("Waiting for default chat channels to load before joining " .. chan .. ".")
        return false, "login_deferred"
      end

      local function finishJoin(prefix)
        OS.HideAddonChannel(chan)
        printMsg(prefix .. chan .. ".")
        emitNetworksChanged()
        Host.PingAll(true)
        return true
      end

      local lowerChan = chan:lower()
      local isOpenSummon = lowerChan:sub(1, 10) == "opensummon"
      if OS.GetChannelIdByName(chan) > 0 then
        if
          isOpenSummon
          and nativeAd
          and isFunc(nativeAd.ResetWalk)
          and (isFunc(nativeAd.ActiveChannelName) and nativeAd.ActiveChannelName() or ""):lower() ~= lowerChan
        then
          pcall(nativeAd.ResetWalk, false)
        end
        return finishJoin("Already on channel ")
      end

      local isDisabled = OS.IsChannelDisabled(chan)
      local function clearRefusals()
        if isOpenSummon and nativeAd and isFunc(nativeAd.ClearRefusal) then
          pcall(nativeAd.ClearRefusal)
        end
        if lowerChan == "summonersunion" and unionAd and isFunc(unionAd.ClearRefusal) then
          pcall(unionAd.ClearRefusal)
        end
      end

      local function verifyJoined()
        if OS.GetChannelIdByName(chan) > 0 then
          finishJoin("Joined channel ")
          return
        end
        if not OS.IsRestricted() then
          local targetAdapter = (lowerChan == "summonersunion" and unionAd)
            or (isOpenSummon and nativeAd)
            or (lowerChan:sub(1, 5) == "wuber" and wuberAd)
            or (lowerChan:sub(1, 4) == "wyft" and wyftAd)
          local facts = getReachFacts(targetAdapter)
          local slotStats = OS.GetChannelSlotStats()
          local stillDisabled = OS.IsChannelDisabled(chan)
          local errPrefix = "Cannot join " .. chan .. ": "
          local activeCount = slotStats and slotStats.count or "?"

          if (facts and facts.channelCapHit) or (slotStats and slotStats.full) then
            printMsg(errPrefix .. "chat channel limit reached (" .. activeCount .. "/" .. (slotStats and slotStats.cap or "?") .. "). Leave an unused channel (/leave <name>) and click Fix again.")
          elseif facts and (facts.refusedReason == "WRONG_PASSWORD" or facts.refusedReason == "CHANNEL_PASSWORD_REQUEST") then
            printMsg(errPrefix .. "channel is password-protected on this realm.")
          elseif facts and facts.refusedReason == "NOT_ALLOWED_IN_CHANNEL" then
            printMsg(errPrefix .. "blocked by server (busy/full right now — try again later).")
          elseif facts and facts.refusedReason then
            printMsg(errPrefix .. OS.RefusalText(facts.refusedReason) .. ".")
          elseif stillDisabled then
            printMsg("Channel " .. chan .. " is disabled in your chat list (" .. activeCount .. " channels active). Type /leave " .. chan .. ", wait a moment, then /join " .. chan .. ".")
          else
            printMsg("Could not auto-join " .. chan .. " (" .. activeCount .. " channels active). Type /join " .. chan .. " in chat (check /chatlist if at WoW's channel limit).")
            if isFunc(ChatFrame_OpenChat) then
              pcall(ChatFrame_OpenChat, "/join " .. chan)
            end
          end
          emitNetworksChanged()
        end
      end

      if isDisabled and not (lowerChan == "summonersunion" and unionFacts and unionFacts.tsuLoaded) and isFunc(OS.LeaveChan) then
        clearRefusals()
        OS.LeaveChan(chan)
        printMsg("Clearing disabled slot for " .. chan .. " and retrying...")
        OS.After(0.6, function()
          if not OS.IsRestricted() then
            OS.JoinChan(chan)
          end
        end)
        OS.After(2.1, verifyJoined)
        emitNetworksChanged()
        return false, "manual_join"
      end

      local function reportCapFull()
        printMsg("Chat channel slots are full. Leave an unused channel (/leave <name>) first.")
        emitNetworksChanged()
        return false, "channel_cap"
      end

      local slotStats = OS.GetChannelSlotStats()
      if not isDisabled and slotStats and slotStats.full then
        return reportCapFull()
      end
      clearRefusals()
      local chanId, joinErr = OS.JoinChan(chan)
      if joinErr == "channel_cap" then
        return reportCapFull()
      end
      if joinErr == "restricted" then
        printMsg("Cannot join channel while restricted. Type /join " .. chan .. " later.")
        emitNetworksChanged()
        return false, "restricted"
      end

      local function maybeResetWalk(adapter, prefix, defaultBase)
        if
          lowerChan:sub(1, #prefix) == prefix
          and adapter
          and isFunc(adapter.ResetWalk)
          and (chanId and chanId > 0 or lowerChan == defaultBase .. (OS.PlayerFaction() == "A" and "a" or "h"))
        then
          pcall(adapter.ResetWalk, false)
        end
      end
      maybeResetWalk(nativeAd, "opensummon", "opensummon")
      maybeResetWalk(wuberAd, "wuber", "wuberride")
      maybeResetWalk(wyftAd, "wyft", "wyftride")

      if chanId and chanId > 0 then
        return finishJoin("Joined channel ")
      end
      OS.After(1.5, verifyJoined)
      emitNetworksChanged()
      return false, "manual_join"
    elseif kind == "enable_nets" then
      if not isTest and OS.IsRestricted() then
        printMsg("Cannot enable networks during combat.")
        return false, "combat"
      end
      local netKey = target:lower()
      if netKey == "" or netKey == "all" then
        local allIds = { "native", "wuber", "wyft", "sumunion" }
        for idx = 1, 4 do
          Host.SetEnabled(allIds[idx], true)
        end
        printMsg(isTest and "[Test Mode] Enabled network adapters." or "Enabled OPENSUM, Wuber, Wyft, and Summoners Union networks.")
        return okResult()
      end
      local adapter = Host.Get(netKey)
      if not adapter or adapter.isStub then
        return false, "invalid_target"
      end
      Host.SetEnabled(adapter.id, true)
      printMsg((isTest and "[Test Mode] Enabled " or "Enabled ") .. Str(adapter.label, adapter.id) .. ".")
      return okResult()
    elseif kind == "price1g" then
      if OS.Driver and isFunc(OS.Driver.SetPrice) then
        OS.Driver.SetPrice(10000)
        printMsg(isTest and "[Test Mode] Set shift price to 1g (Wuber minimum)." or "Shift price set to 1g (minimum for Wuber visibility).")
        return okResult()
      end
      return false, "unavailable"
    elseif kind == "resume_shift" then
      if OS.Driver and isFunc(OS.Driver.Resume) then
        OS.Driver.Resume()
        return okResult()
      end
      return false, "unavailable"
    elseif kind == "open_settings" then
      if OS.MainWindow and isFunc(OS.MainWindow.ShowTab) then
        OS.MainWindow.ShowTab("settings")
        if isTest then
          printMsg("[Test Mode] Opened settings tab.")
          return true, "test_mode"
        end
        return true
      end
      if isTest then
        printMsg("[Test Mode] Simulated opening settings tab.")
        return true, "test_mode"
      end
      return false, "unavailable"
    end
    return false, "unknown_fix"
  end
end

-- ==== Request Routing, Ride Events & Combat Flush ====

do
  local function resolveAdapter(id, nativeOnly)
    if type(id) ~= "string" or id == "" then
      return nil
    end
    local lowerId = id:lower()
    if lowerId == "whisper" or lowerId == "chat" or (nativeOnly and lowerId ~= "native") then
      return nil
    end
    local adapter = Host.Get(lowerId)
    return (adapter and Host.IsEnabled(adapter.id) and not adapter.readOnly) and adapter or nil
  end

  -- Prefer native OPENSUM whenever present in sources so two OpenSummons peers
  -- communicate directly even when a bridge carried a newer timestamp.
  local function pickSendAdapter(primaryId, sources, nativeOnly)
    if primaryId == "whisper" or primaryId == "chat" then
      return nil
    end
    nativeOnly = not not nativeOnly
    if primaryId == "native" then
      local nativeAd = resolveAdapter("native", nativeOnly)
      if nativeAd then
        return nativeAd
      end
    end
    if type(sources) == "table" then
      for idx = 1, #sources do
        if sources[idx] == "native" then
          local nativeAd = resolveAdapter("native", nativeOnly)
          if nativeAd then
            return nativeAd
          end
        end
      end
    end
    local primary = resolveAdapter(primaryId, nativeOnly)
    if primary then
      return primary
    end
    if type(sources) == "table" and #sources > 0 then
      local bestAdapter
      local bestPrio = -1
      for idx = 1, #sources do
        local cand = resolveAdapter(sources[idx], nativeOnly)
        if cand then
          local prio = adapterPriority(cand.id)
          if prio > bestPrio then
            bestAdapter = cand
            bestPrio = prio
          end
        end
      end
      return bestAdapter
    end
    return primaryId == nil and resolveAdapter("native", nativeOnly) or nil
  end

  local function sendToAdapter(adapterId, method, ...)
    local adapter = pickSendAdapter(adapterId)
    if adapter and isFunc(adapter[method]) then
      local ok, sent, detail = pcall(adapter[method], adapter, ...)
      if not ok then
        return false, sent
      end
      return not not sent, detail
    end
    return false, "no_adapter"
  end

  function Host.CanSendRequest(driver, isQuickRide, isMageScroll)
    if type(driver) ~= "table" then
      return false
    end
    local adapter = pickSendAdapter(driver.adapterId, driver.sources, isQuickRide or isMageScroll == true)
    return not not (adapter and isFunc(adapter.SendRequest))
  end

  function Host.SendRequest(driver, req)
    if type(driver) ~= "table" then
      return false, nil, "invalid_driver"
    end
    local adapter = pickSendAdapter(
      driver.adapterId,
      driver.sources,
      type(req) == "table" and (req.isQuickRide == true or req.isMageScroll == true)
    )
    if not adapter or not isFunc(adapter.SendRequest) then
      return false, nil, "no_adapter"
    end

    local payload = req
    if type(req) == "table" and req.destWire == nil and type(driver.destWire) == "string" and driver.destWire ~= "" then
      payload = {
        id = req.id,
        dest = req.dest,
        destWire = driver.destWire,
        fromZone = req.fromZone,
        price = req.price,
        note = req.note,
        isQuickRide = req.isQuickRide,
        isMageScroll = req.isMageScroll,
      }
    end

    local ok, sent, detail = pcall(adapter.SendRequest, adapter, driver.rawName or driver.name, payload)
    if not ok then
      return false, adapter.id, sent
    end
    return not not sent, adapter.id, detail
  end

  for _, method in pairs({
    "SendAccept",
    "SendDecline",
    "SendCancel",
    "SendQueuePos",
    "SendStage",
    "SendLanded",
    "SendSummonAccepted",
  }) do
    Host[method] = function(adapterId, ...)
      return sendToAdapter(adapterId, method, ...)
    end
  end
end

function Host.OnIncomingRequest(adapterId, req)
  if type(req) == "table" then
    req.adapterId = adapterId
    OS.Emit("RIDE_REQUEST", req)
  end
end

function Host.OnRideEvent(adapterId, evt)
  if type(evt) == "table" then
    evt.adapterId = adapterId
    OS.Emit("RIDE_EVENT", evt)
  end
end

function Host.FlushCombatDeferred()
  if OS.IsRestricted() then
    return
  end
  if next(deferredDisableClose) ~= nil then
    local pending = deferredDisableClose
    deferredDisableClose = {}
    for adapterId, shift in pairs(pending) do
      local adapter = not Host.IsEnabled(adapterId) and adapters[adapterId] or nil
      if adapter and not adapter.readOnly and isFunc(adapter.CloseShift) then
        local chanName = (isFunc(adapter.ActiveChannelName) and adapter.ActiveChannelName())
          or (isFunc(adapter.ReachFacts) and adapter.ReachFacts().channel)
        if OS.IsTestMode() or (type(chanName) == "string" and chanName ~= "" and OS.GetChannelIdByName(chanName) > 0) then
          forceEnabledAdapterId = adapterId
          pcall(adapter.CloseShift, adapter, shift)
          forceEnabledAdapterId = nil
        end
      end
    end
  end

  if deferredClose then
    local shift = deferredClose
    deferredClose = nil
    Host.CloseShift(shift)
  elseif deferredBroadcast then
    deferredBroadcast = false
    if OS.Driver and OS.Driver.IsBroadcasting and OS.Driver.IsBroadcasting() then
      Host.BroadcastShift(OS.Driver.GetShift())
    end
  end
end

OS.On("BLOCKLIST_CHANGED", bumpVersion)
OS.On("TESTMODE_CHANGED", bumpVersion)

-- ==== Reload Driver Cache & Lifecycle Tickers ====

do
  local pendingColdRestore = nil

  local CACHE_FIELD_TYPES = {
    key = "string",
    name = "string",
    rawName = "string",
    dest = "string",
    destKey = "string",
    destWire = "string",
    faction = "string",
    note = "string",
    state = "string",
    price = "number",
    seats = "number",
    queue = "number",
    mapID = "number",
    x = "number",
    y = "number",
    driverLevel = "number",
    ts = "number",
    quickRide = "boolean",
    readOnly = "boolean",
    mageScroll = "boolean",
    magePrice = "number",
    warlockOpen = "boolean",
    resting = "boolean",
  }

  local function safeCacheStr(val)
    return type(val) == "string" and not IsSecret(val) and val or nil
  end

  local function getRuleset()
    return isFunc(OS.DetectRuleset) and Str(OS.DetectRuleset(), "") or ""
  end

  local function sortByTsDesc(a, b)
    return a.ts > b.ts
  end

  local function getCacheIdentity()
    if OS.IsTestMode() or type(OS.db) ~= "table" or type(OS.db.stats) ~= "table" then
      return
    end
    local epoch = OS.Epoch()
    if type(epoch) ~= "number" or not OptNum(epoch) or epoch < 1000000000 then
      return
    end
    if isFunc(time) then
      local ok, nowWall = pcall(time)
      if not ok or type(nowWall) ~= "number" or not OptNum(nowWall) or nowWall < 1000000000 then
        return
      end
    end
    local playerName = OS.PlayerName()
    local faction = OS.PlayerFaction()
    if IsSecret(playerName) or IsSecret(faction) or (faction ~= "H" and faction ~= "A") then
      return
    end
    local nameKey = Key(playerName)
    local realmKey = Str(OS.PlayerRealm(), ""):lower():gsub("[%s'%-]+", "")
    if nameKey == "" or nameKey == "unknown" or realmKey == "unknown" then
      return
    end
    return nameKey .. "@" .. realmKey .. "@" .. faction, faction, OS.db.stats, epoch, realmKey
  end

  -- Validate and convert a sighting between monotonic GetTime() (in-memory) and
  -- wall-clock epoch seconds (SavedVariables across /reload).
  local function sanitizeCacheRecord(rec, faction, adapter, restoreAdapterId, ttl, now, epoch, fallbackKey)
    if not safeTable(rec) or IsSecret(rec._testMode) or rec._testMode then
      return
    end
    for field, expectedType in pairs(CACHE_FIELD_TYPES) do
      local val = rec[field]
      if val ~= nil and (IsSecret(val) or type(val) ~= expectedType or (expectedType == "number" and not OptNum(val))) then
        return
      end
    end

    local keyCand = rec.key or fallbackKey
    local rawDest = rec.dest
    local rawTs = rec.ts
    if rec.faction ~= faction or not keyCand or not rawDest or not rawTs then
      return
    end

    local age = restoreAdapterId and (epoch - rawTs) or (now - rawTs)
    if (restoreAdapterId and age < -5) or age > ttl then
      return
    end

    local dispName = rec.name or ""
    local rawName = rec.rawName or ""
    local state = rec.state == nil and "open" or rec.state:lower()
    local fullName = OS.FullName(rawName ~= "" and rawName or dispName)
    local normKey = Key(fullName)
    local normKeyCand = Key(keyCand)
    local normDest, normDestKey = OS.Places.Normalize(rawDest)
    if fullName == "" or normKeyCand == "" or normKey == "" or normDest == "" or not ACTIVE_STATES[state] then
      return
    end
    if
      OS.IsSelf(fullName)
      or OS.IsSelf(normKeyCand)
      or OS.IsOtherRuleset(fullName)
      or OS.IsOtherRuleset(normKeyCand)
      or isDriverBlocked(normKey)
      or isDriverBlocked(normKeyCand)
    then
      return
    end

    local cleanName = OS.CleanName(dispName)
    if cleanName == "" then
      cleanName = OS.CleanName(fullName)
    end
    local mapID, x, y = sanitizeCoords(rec)
    local rawWire = rec.destWire
    local readOnly = rec.readOnly == true or adapter.readOnly == true
    local isNative = adapter.id == "native"
    local driverLevel = isNative and clampInt(rec.driverLevel, 80) or 0
    local quickRide = isNative and not readOnly and rec.quickRide == true and driverLevel >= 20
    local mageScroll = isNative and rec.mageScroll == true
    local magePrice = mageScroll and clampInt(rec.magePrice, 999999999) or 0
    local warlockOpen = rec.warlockOpen ~= false
    local resting = isNative and rec.resting == true

    return normKey, {
      adapterId = restoreAdapterId,
      key = normKey,
      name = cleanName,
      rawName = fullName,
      dest = normDest,
      destKey = normDestKey,
      destWire = Sanitize(rawWire and rawWire ~= "" and rawWire or normDest, 32),
      mapID = mapID,
      x = x,
      y = y,
      price = clampInt(rec.price, 999999999),
      state = state,
      seats = clampSeats(rec.seats),
      queue = clampInt(rec.queue, 99),
      faction = faction,
      note = Sanitize(rec.note, 64),
      quickRide = quickRide,
      driverLevel = driverLevel,
      readOnly = readOnly,
      mageScroll = mageScroll,
      magePrice = magePrice,
      warlockOpen = warlockOpen,
      resting = resting,
      ts = restoreAdapterId and (now - max(0, age)) or (epoch - max(0, age)),
    }
  end

  function Host.SaveDriverCache()
    local charKey, faction, stats, epoch = getCacheIdentity()
    if not charKey then
      return 0
    end
    Host.Prune(true)
    local now = OS.Now()
    local cache = stats.driverCache
    if not safeTable(cache) then
      cache = {}
    end

    for bucketKey, entry in pairs(cache) do
      local savedAt = safeTable(entry) and OptNum(entry.savedAt)
      if not safeCacheStr(bucketKey) or not savedAt or epoch - savedAt > 1800 or savedAt > epoch + 60 then
        cache[bucketKey] = nil
      end
    end

    local savedByAdapter = {}
    local savedTotal = 0
    for adapterId, bucket in pairs(sightings) do
      local adapter = adapters[adapterId]
      if adapter and Host.IsEnabled(adapterId) and type(bucket) == "table" then
        local ttl = getAdapterTtl(adapterId, adapter)
        local list = {}
        for driverKey, entry in pairs(bucket) do
          if safeCacheStr(driverKey) then
            local _, sanitized = sanitizeCacheRecord(entry, faction, adapter, nil, ttl, now, epoch, driverKey)
            if sanitized then
              list[#list + 1] = sanitized
            end
          end
        end
        if #list > 1 then
          table.sort(list, sortByTsDesc)
        end
        for idx = 151, #list do
          list[idx] = nil
        end
        if #list > 0 then
          savedByAdapter[adapterId] = list
          savedTotal = savedTotal + #list
        end
      end
    end

    if savedTotal > 0 then
      cache[charKey] = {
        savedAt = epoch,
        faction = faction,
        ruleset = getRuleset(),
        data = savedByAdapter,
      }
      stats.driverCache = cache
    else
      cache[charKey] = nil
      stats.driverCache = next(cache) ~= nil and cache or nil
    end
    return savedTotal
  end

  function Host.RestoreDriverCache()
    local charKey, faction, stats, epoch = getCacheIdentity()
    if not charKey then
      return 0
    end
    pendingColdRestore = false
    local cache = stats.driverCache
    if not safeTable(cache) then
      return 0
    end
    local entry = cache[charKey]
    if
      not safeTable(entry)
      or not safeTable(entry.data)
      or safeCacheStr(entry.faction) ~= faction
      or (entry.ruleset ~= nil and not safeCacheStr(entry.ruleset))
    then
      return 0
    end
    local savedRuleset = entry.ruleset or ""
    local curRuleset = getRuleset()
    if savedRuleset ~= "" and curRuleset ~= "" and savedRuleset ~= curRuleset then
      return 0
    end

    local now = OS.Now()
    local restored = 0
    for adapterId, list in pairs(entry.data) do
      local adapter = safeCacheStr(adapterId) and adapters[adapterId]
      if adapter and Host.IsEnabled(adapterId) and safeTable(list) then
        local bucket = sightings[adapterId]
        if not bucket then
          bucket = {}
          sightings[adapterId] = bucket
          sightingCounts[adapterId] = 0
        end
        local ttl = getAdapterTtl(adapterId, adapter)
        local count = sightingCounts[adapterId] or 0
        for idx = 1, #list do
          if count >= 250 then
            break
          end
          local normKey, rec = sanitizeCacheRecord(list[idx], faction, adapter, adapterId, ttl, now, epoch)
          if normKey then
            local altKey = OS.AltRealmlessKey(normKey)
            if bucket[normKey] == nil and (not altKey or bucket[altKey] == nil) then
              bucket[normKey] = rec
              count = count + 1
              sightingCounts[adapterId] = count
              restored = restored + 1
            end
          end
        end
      end
    end

    if restored > 0 then
      bumpVersion()
      emitDriversChanged()
    end
    return restored
  end

  OS.On("DB_READY", function()
    bumpVersion()
    local charKey, _, _, _, realmKey = getCacheIdentity()
    local hasCache = not OS.IsTestMode()
      and type(OS.db) == "table"
      and type(OS.db.stats) == "table"
      and safeTable(OS.db.stats.driverCache)
    if charKey then
      if Host.RestoreDriverCache() == 0 and realmKey == "" and hasCache then
        pendingColdRestore = true
      end
    elseif hasCache then
      pendingColdRestore = true
    end
  end)

  OS.RegisterEvent("PLAYER_LOGIN", function()
    if pendingColdRestore then
      pendingColdRestore = false
      Host.RestoreDriverCache()
    end
  end)

  OS.RegisterEvent("PLAYER_LOGOUT", Host.SaveDriverCache)

  OS.On("DRIVERS_CHANGED", function()
    if not insideDriversChanged then
      bumpVersion()
    end
  end)

  OS.Every(5, function()
    Host.Prune()
    if Host.HasCombatDeferred() and not OS.IsRestricted() then
      if OS.Driver and isFunc(OS.Driver.OnCombatExit) then
        OS.Driver.OnCombatExit()
      end
      Host.FlushCombatDeferred()
    end
    if OS.Driver and OS.Driver.IsBroadcasting and OS.Driver.IsBroadcasting() then
      local now = OS.Now()
      if nextHeartbeatAt <= 0 then
        scheduleHeartbeat(now)
      elseif now >= nextHeartbeatAt then
        Host.BroadcastShift(OS.Driver.GetShift())
      end
    end
  end)
end

-- ==== SmarterFilter Search Engine ====

-- Leading semicolon prevents Lua 5.1 ambiguous-call syntax errors before an IIFE.
;(function()
  local tconcat = table.concat
  local mapZoneCache, mapZoneCount = {}, 0
  local placeCache, placeCount = {}, 0
  -- KEEP EXACT NAMES hv, hc: tests inspect debug.getupvalue(OS.SmarterFilter, ...).
  local hc, hcCount, hv = {}, 0, -1
  local lastGetMapInfo, lastPlaces, secretFn, lowerUtf8Fn

  local function safeStr(val)
    return type(val) == "string" and not (secretFn and secretFn(val)) and val or ""
  end

  local function safeTbl(val)
    return type(val) == "table" and not (secretFn and secretFn(val))
  end

  local function safeMapId(val)
    return type(val) == "number" and not (secretFn and secretFn(val)) and val > 0 and val < 1000000000 and val == val and floor(val) or 0
  end

  local function normText(text)
    if text == "" then
      return ""
    end
    if not text:find("[^%w ]") then
      text = text:lower()
    else
      text = lowerUtf8Fn and lowerUtf8Fn(text) or text:lower()
      if text:find("\226", 1, true) then
        text = text:gsub("\226\128\153", "'")
      end
      if text:find("['`]") then
        text = text:gsub("['`]", "")
      end
      if text:find("[%c%p]") then
        text = text:gsub("[%c%p]", " ")
      end
    end
    if text:find("  ", 1, true) then
      text = text:gsub("%s+", " ")
    end
    local firstByte, lastByte = text:byte(1), text:byte(-1)
    if firstByte == 32 or lastByte == 32 then
      text = text:match("^%s*(.-)%s*$") or ""
    end
    return text
  end

  -- Return (zoneName, cacheableFlag); uncacheable when GetMapInfo fails or returns secrets.
  local function getMapZoneName(mapID, getMapInfoFn)
    local cached = mapZoneCache[mapID]
    if cached ~= nil then
      return cached, 1
    end
    local ok, info = pcall(getMapInfoFn, mapID)
    if not ok or (secretFn and secretFn(info)) then
      return ""
    end
    cached = ""
    if type(info) == "table" then
      local mapName = info.name
      if secretFn and secretFn(mapName) then
        return ""
      end
      if type(mapName) == "string" and mapName ~= "" then
        cached = normText(mapName)
      end
    end
    if mapZoneCount >= 128 then
      mapZoneCache, mapZoneCount = {}, 0
    end
    mapZoneCache[mapID], mapZoneCount = cached, mapZoneCount + 1
    return cached, 1
  end

  local function appendStrings(parts, count, list)
    if safeTbl(list) then
      for idx = 1, #list do
        local item = safeStr(list[idx])
        if item ~= "" then
          count = count + 1
          parts[count] = item
        end
      end
    end
    return count
  end

  local function getPlaceHaystack(place, byKeyFn)
    local cached = placeCache[place]
    if cached ~= nil then
      return cached
    end
    local parts, count = {}, 0
    local zone = safeStr(place.zone)
    count = appendStrings(parts, count, { safeStr(place.name), safeStr(place.key), zone, safeStr(place.kind) })
    count = appendStrings(parts, count, place.aliases)
    if zone ~= "" and byKeyFn then
      local zonePlace = byKeyFn(zone)
      if safeTbl(zonePlace) and zonePlace ~= place then
        count = appendStrings(parts, count, zonePlace.aliases)
      end
    end
    cached = count > 0 and normText(tconcat(parts, " ", 1, count)) or ""
    if placeCount >= 256 then
      placeCache, placeCount = {}, 0
    end
    placeCache[place], placeCount = cached, placeCount + 1
    return cached
  end

  local ADAPTER_TOKENS = {
    os = "native",
    opensum = "native",
    opensummon = "native",
    opensummons = "native",
    wuber = "wuber",
    wy = "wyft",
    wyft = "wyft",
    su = "sumunion",
    union = "sumunion",
    sumunion = "sumunion",
    chat = "chat",
  }

  local SPECIAL_TOKENS = {
    w = "wuber",
    u = "sumunion",
    mage = 1,
    magess = 1,
    mss = 1,
  }

  local function matchesAdapterToken(drv, adapterId)
    local primary = safeStr(drv.adapterId)
    if primary == adapterId or primary:lower() == adapterId then
      return 1
    end
    local sources = drv.sources
    if safeTbl(sources) then
      for idx = 1, #sources do
        primary = safeStr(sources[idx])
        if primary == adapterId or primary:lower() == adapterId then
          return 1
        end
      end
    end
  end

  local function matchesSpecialToken(drv, token)
    local kind = SPECIAL_TOKENS[token]
    if kind == 1 then
      local mageScroll = drv.mageScroll
      return not (secretFn and secretFn(mageScroll)) and mageScroll == true
    end
    return kind and matchesAdapterToken(drv, kind)
  end

  function Host.SmarterFilter(list, query)
    secretFn = type(issecretvalue) == "function" and issecretvalue or nil
    lowerUtf8Fn = isFunc(OS.LowerUtf8) and OS.LowerUtf8
    if not safeTbl(list) or #list == 0 then
      return {}
    end
    query = normText(Str and Str(query, "") or safeStr(query))
    if query == "" then
      return list
    end

    local textTokens = {}
    local textCount = 0
    local adapterCount = 0
    local adapterFilters, hasSpecial, wordPrefixTokens

    for token in query:gmatch("%S+") do
      local netId = ADAPTER_TOKENS[token]
      if netId then
        adapterFilters = adapterFilters or {}
        adapterCount = adapterCount + 1
        adapterFilters[adapterCount] = netId
      else
        textCount = textCount + 1
        textTokens[textCount] = token
        local specKind = SPECIAL_TOKENS[token]
        if specKind then
          hasSpecial = 1
          if specKind ~= 1 then
            wordPrefixTokens = wordPrefixTokens or {}
            wordPrefixTokens[textCount] = " " .. token
          end
        end
      end
    end

    local out = {}
    local placesMod = safeTbl(OS.Places) and OS.Places
    local getMapInfoFn = safeTbl(C_Map) and isFunc(C_Map.GetMapInfo) and C_Map.GetMapInfo
    if placesMod ~= lastPlaces then
      lastPlaces, placeCache, placeCount, hc, hcCount = placesMod, {}, 0, {}, 0
    end
    if getMapInfoFn ~= lastGetMapInfo then
      lastGetMapInfo, mapZoneCache, mapZoneCount, hc, hcCount = getMapInfoFn, {}, 0, {}, 0
    end
    local curVersion = Host.GetDriversVersion()
    if hv ~= curVersion then
      hv, hc, hcCount = curVersion, {}, 0
    end

    local byKeyFn = placesMod and isFunc(placesMod.ByKey) and placesMod.ByKey
    local matchPlaceFn = placesMod and isFunc(placesMod.Match) and placesMod.Match

    for idx = 1, #list do
      local drv = list[idx]
      if type(drv) == "table" and not (secretFn and secretFn(drv)) then
        local passAdapters = 1
        if adapterCount > 0 then
          for aIdx = 1, adapterCount do
            if not matchesAdapterToken(drv, adapterFilters[aIdx]) then
              passAdapters = nil
              break
            end
          end
        end

        if passAdapters then
          if textCount == 0 or (hasSpecial and textCount == 1 and matchesSpecialToken(drv, textTokens[1])) then
            out[#out + 1] = drv
          else
            local cached = hc[drv]
            local haystack
            if
              not secretFn
              and cached
              and cached[2] ~= ""
              and cached[2] == drv.name
              and cached[3] == drv.dest
              and cached[4] == (drv.destWire or "")
              and cached[5] == (drv.destKey or "")
              and cached[6] == (drv.note or "")
              and cached[7] == (drv.mapID or 0)
            then
              haystack = cached[1]
            else
              local name = safeStr(drv.name)
              name = name ~= "" and name or safeStr(drv.rawName)
              name = name ~= "" and name or safeStr(drv.key)
              local dest = safeStr(drv.dest)
              local destWire = safeStr(drv.destWire)
              local destKey = safeStr(drv.destKey)
              local note = safeStr(drv.note)
              local mapID = safeMapId(drv.mapID)

              if
                cached
                and cached[2] == name
                and cached[3] == dest
                and cached[4] == destWire
                and cached[5] == destKey
                and cached[6] == note
                and cached[7] == mapID
              then
                haystack = cached[1]
              else
                local place = placesMod and (destKey ~= "" and byKeyFn and byKeyFn(destKey) or dest ~= "" and matchPlaceFn and matchPlaceFn(dest))
                haystack = normText(
                  name
                    .. " "
                    .. dest
                    .. (destKey ~= "" and destKey ~= dest and destKey ~= dest:lower() and (" " .. destKey) or "")
                    .. (destWire ~= "" and destWire ~= dest and (" " .. destWire) or "")
                    .. (note ~= "" and (" " .. note) or "")
                )
                if safeTbl(place) then
                  local placeText = getPlaceHaystack(place, byKeyFn)
                  if placeText ~= "" then
                    haystack = haystack ~= "" and (haystack .. " " .. placeText) or placeText
                  end
                end
                local cacheable = 1
                if mapID > 0 and getMapInfoFn then
                  local zoneText
                  zoneText, cacheable = getMapZoneName(mapID, getMapInfoFn)
                  if zoneText ~= "" then
                    haystack = haystack ~= "" and (haystack .. " " .. zoneText) or zoneText
                  end
                end
                if cacheable then
                  if hcCount >= 1024 then
                    hc, hcCount = {}, 0
                  end
                  hc[drv], hcCount = { haystack, name, dest, destWire, destKey, note, mapID }, hcCount + 1
                end
              end
            end

            local matched = 1
            for tIdx = 1, textCount do
              local tok = textTokens[tIdx]
              if not (hasSpecial and matchesSpecialToken(drv, tok)) then
                local pos = haystack:find(tok, 1, true)
                if not pos or (pos > 1 and wordPrefixTokens and wordPrefixTokens[tIdx] and not haystack:find(wordPrefixTokens[tIdx], pos - 1, true)) then
                  matched = nil
                  break
                end
              end
            end
            if matched then
              out[#out + 1] = drv
            end
          end
        end
      end
    end

    return out
  end

  OS.SmarterFilter = Host.SmarterFilter
end)()
