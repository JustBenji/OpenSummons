local _, OS = ...

-- ==== Driver Module & Mutable State ====

local Driver = {}
OS.Driver = Driver

local function isFunc(val)
  return type(val) == "function"
end

local function isTable(val)
  return type(val) == "table"
end

local function isString(val)
  return type(val) == "string"
end

Driver.state = "closed"
Driver.manualPause = false
Driver.queue = {}
Driver.crewStatus = {}
Driver.rosterKeys = {}
Driver.pendingInvites = {}
Driver._bgKick = {}
Driver.pendingSummonAt = 0
Driver.lastSummonCastAt = 0
Driver.lastSummonFailAt = 0
Driver.lastRiderAskAt = 0

local offlineTimerPending = false
local rosterDirty = false
local coordsCacheAt = -1
local lastShardCount
local lastSeats
local lastCanInvite
local lastInvitedKey

-- Forward declarations for mutually recursive module helpers.
local cleanupEntry
local sendQueuePositions
local broadcastShiftIfChanged
local evaluateAutoPause
local checkArrivalVisibility
local sendEntryStage

-- ==== Core Predicates & Stats Helpers ====

local function driverCfg()
  return (OS.db and OS.db.driver) or {}
end

local function clampFloor(val, fallback)
  return math.max(0, math.floor(OS.Num(val, fallback or 0)))
end

local function isStrictTrue(val)
  return not OS.IsSecret(val) and val == true
end

local function canWarlock(cfg)
  return cfg.warlockEnabled ~= false and OS.IsQuickRideEligible()
end

local function isMageScrollEnabled(cfg)
  return cfg.mageScrollEnabled == true
end

local function printError(msg)
  OS.Print(msg)
  if UIErrorsFrame and isFunc(UIErrorsFrame.AddMessage) then
    pcall(UIErrorsFrame.AddMessage, UIErrorsFrame, msg, 1, 0.25, 0.25)
  end
end

function Driver.FlushStatsTime()
  if Driver.state ~= "open" then
    Driver._openSince = nil
    return 0
  end
  if type(Driver._openSince) ~= "number" then
    return 0
  end
  local now = OS.Now()
  if OS.IsTestMode() or now < Driver._openSince then
    Driver._openSince = now
    return 0
  end
  local elapsed = math.floor(now - Driver._openSince)
  if elapsed >= 1 then
    Driver._openSince = Driver._openSince + elapsed
    if isFunc(OS.RecordDriverTime) then
      OS.RecordDriverTime(elapsed)
    end
    return elapsed
  end
  return 0
end

local function isBillable(entry)
  return entry and (
    isStrictTrue(entry.paid)
    or entry.stage == "paid"
    or clampFloor(entry.paidAmount, 0) > 0
    or (
      (entry.stage == "arrived" or entry.stage == "portal" or entry.stage == "summon_accepted" or (entry._farAt and entry._nearAt))
      and clampFloor(entry.price, 0) <= 0
    )
  )
end

local function recordRideStats(entry)
  if not entry or entry._testMode or OS.IsTestMode() then
    return
  end
  local copper = entry.paidAmount ~= nil and clampFloor(entry.paidAmount, 0)
    or (isStrictTrue(entry.paid) and clampFloor(entry.price, 0) or 0)
  local source = entry.isMageScroll and "mage" or (entry.adapterId or "native")
  if not entry._statRec then
    entry._statRec = true
    entry._recCopper = copper
    if isFunc(OS.RecordDriverRide) then
      OS.RecordDriverRide(copper, source)
    elseif isFunc(OS.RecordSummon) then
      OS.RecordSummon()
    end
  else
    -- Record only positive copper increments when post-completion tips arrive.
    local delta = copper - clampFloor(entry._recCopper, 0)
    if delta > 0 then
      entry._recCopper = copper
      if isFunc(OS.RecordDriverRide) then
        OS.RecordDriverRide(delta, source, true)
      end
    end
  end
end

function Driver.TipInfo(entry, thresholdPct)
  local rec = (not OS.IsSecret(entry) and isTable(entry)) and entry or nil
  local agreed = rec and math.min(2147483647, clampFloor(rec.price, 0)) or 0
  local paid = rec and (
    rec.paidAmount ~= nil and math.min(2147483647, clampFloor(rec.paidAmount, 0))
    or (isStrictTrue(rec.paid) and agreed or 0)
  ) or 0
  local cfg = driverCfg()
  local enabled = true
  if thresholdPct == nil then
    enabled = not OS.IsSecret(cfg.tipThanksEnabled) and cfg.tipThanksEnabled ~= false
    thresholdPct = cfg.tipThresholdPct
  end
  thresholdPct = OS.ClampTipPct(thresholdPct)
  local tip = math.max(0, paid - agreed)
  -- Exact integer cross-multiplication avoids floating-point threshold drift.
  return {
    agreed = agreed,
    paid = paid,
    pct = thresholdPct,
    tip = tip,
    isTip = enabled and tip > 0 and (agreed == 0 or tip * 100 >= agreed * thresholdPct),
  }
end

function Driver.BuildThanksText(entry, maxBytes)
  local limit
  if maxBytes ~= nil then
    limit = math.floor(OS.Num(maxBytes, 0))
    if limit <= 0 then
      return ""
    end
  end
  local rec = (not OS.IsSecret(entry) and isTable(entry)) and entry or nil
  local cfg = driverCfg()
  local info = Driver.TipInfo(rec)
  local function cleanField(val, cap)
    return (not OS.IsSecret(val) and isString(val)) and OS.Sanitize(val, cap) or ""
  end
  local dest = rec and cleanField(rec.dest, 40) or ""
  if dest == "" then
    dest = cleanField(cfg.dest, 40)
  end
  if dest == "" then
    dest = "Orgrimmar"
  end
  local vars = {
    rider = rec and (not OS.IsSecret(rec.rider) and isString(rec.rider) and rec.rider) or "",
    driver = OS.PlayerName(),
    dest = dest,
    price = info.agreed == 0 and "Free" or info.agreed,
    paid = info.paid,
    tip = info.tip,
  }
  local tipTpl = info.isTip and cleanField(cfg.tipThanksText, 180) or ""
  local thanksTpl = cleanField(cfg.thanksText, 180)
  local defaultTpl = OS.DEFAULTS.driver.thanksText
  local text = tipTpl ~= "" and OS.FormatTemplate(tipTpl, vars) or ""
  if text == "" and thanksTpl ~= "" and thanksTpl ~= tipTpl then
    text = OS.FormatTemplate(thanksTpl, vars)
  end
  if text == "" then
    text = OS.FormatTemplate(defaultTpl, vars)
  end
  if text == "" then
    text = defaultTpl
  end
  if not limit or #text <= limit then
    return text
  end
  local cut = OS.TruncUtf8(text, limit)
  if text:byte(#cut + 1) ~= 32 then
    local lastSpace = cut:match(".*() ")
    if lastSpace and lastSpace > 1 and lastSpace > limit * 0.5 then
      cut = cut:sub(1, lastSpace - 1)
    end
  end
  return cut:gsub(" +$", "")
end

-- ==== Identity, Keys & Completed Record Helpers ====

local function isStructuredAdapter(adapterId)
  return adapterId and adapterId ~= "whisper"
end

local function supportsQueueProtocol(adapterId)
  return isStructuredAdapter(adapterId) and adapterId ~= "sumunion"
end

local function freeLabel(entry)
  return (entry.isQuickRide or entry.isMageScroll or entry.adapterId == "sumunion" or entry.adapterId == "wyft")
    and "Free" or nil
end

local function keysMatch(keyA, keyB)
  if not keyA or not keyB or keyA == "" or keyB == "" then
    return false
  end
  if keyA == keyB then
    return true
  end
  local altA = OS.AltRealmlessKey(keyA)
  if altA and altA == keyB then
    return true
  end
  local altB = OS.AltRealmlessKey(keyB)
  return altB ~= nil and altB == keyA
end

local function lookupByKey(map, key)
  if not map or not key or key == "" then
    return nil
  end
  local val = map[key]
  if val ~= nil then
    return val
  end
  local alt = OS.AltRealmlessKey(key)
  return alt and map[alt] or nil
end

local function clearPendingInvite(key)
  if not key or key == "" then
    return false
  end
  local alt = OS.AltRealmlessKey(key)
  local removed = false
  local pending = Driver.pendingInvites
  if pending[key] ~= nil then
    pending[key] = nil
    removed = true
  end
  if alt and pending[alt] ~= nil then
    pending[alt] = nil
    removed = true
  end
  if lastInvitedKey and keysMatch(lastInvitedKey, key) then
    lastInvitedKey = nil
  end
  return removed
end

local function cancelUnionPending(target)
  local adapter = OS.AdapterHost and OS.AdapterHost.Get("sumunion")
  return not not (adapter and isFunc(adapter.CancelPendingOk) and adapter.CancelPendingOk(target))
end

local function emitChanged()
  OS.Emit("DRIVER_CHANGED")
end

local function recordCompleted(entry, completedAt, leftEarly)
  if not entry then
    return nil
  end
  local ts = completedAt or OS.Now()
  local isBgFree = Driver._IsBgFree(entry)
  local rec = {
    id = entry.id,
    rider = entry.rider,
    rawRider = entry.rawRider,
    key = entry.key,
    adapterId = entry.adapterId,
    dest = entry.dest,
    price = entry.price,
    paid = isStrictTrue(entry.paid),
    paidAmount = entry.paidAmount,
    isQuickRide = entry.isQuickRide == true,
    isMageScroll = entry.isMageScroll == true,
    thanked = isStrictTrue(entry.thanked),
    _statRec = entry._statRec == true,
    _recCopper = entry._recCopper,
    _testMode = entry._testMode == true,
    completedAt = ts,
    stage = "completed",
    status = "completed",
  }
  if leftEarly == true and not OS.IsSecret(entry.thanked) and entry.thanked ~= true and not isBgFree then
    rec.thanksUntil = ts + 5
  end
  local laneField = rec.isMageScroll and "lastCompletedMss" or "lastCompletedSum"
  -- Preserve an active unthanked completion within its 30s window over an already-thanked one.
  local function keepExistingUnthanked(existing)
    if OS.IsSecret(existing) or not isTable(existing) or OS.IsSecret(existing.thanked) or existing.thanked == true then
      return false
    end
    local untilAt = existing.thanksUntil
    return (rec.thanked and ts < (existing.completedAt or 0) + 30)
      or (isBgFree and not OS.IsSecret(untilAt) and type(untilAt) == "number" and ts < untilAt)
  end
  if not keepExistingUnthanked(Driver[laneField]) then
    Driver[laneField] = rec
  end
  if not keepExistingUnthanked(Driver.lastCompleted) then
    Driver.lastCompleted = rec
  end
  local pendTrade = Driver._pendTrade
  local tradeState = Driver.tradeState
  if pendTrade and pendTrade.id == rec.id then
    if clampFloor(pendTrade.offered, 0) > 0 then
      pendTrade.entry = rec
    else
      Driver._pendTrade = nil
    end
  end
  if tradeState.open and tradeState.reqId == rec.id then
    tradeState.entry = rec
  end
  return rec
end

local function clearCompletedSlots(kind, reqId)
  if OS.IsSecret(kind) or OS.IsSecret(reqId) then
    return 0, nil
  end
  local lane = (kind == "sum" or kind == "mss") and kind or nil
  local lastAny = Driver.lastCompleted
  local lastSum = Driver.lastCompletedSum
  local lastMss = Driver.lastCompletedMss
  local cleared = 0
  local function matches(rec)
    return rec ~= nil and (reqId == nil or rec.id == reqId)
  end
  if lane ~= "mss" and matches(lastSum) then
    Driver.lastCompletedSum = nil
    cleared = cleared + 1
  end
  if lane ~= "sum" and matches(lastMss) then
    Driver.lastCompletedMss = nil
    cleared = cleared + 1
  end
  if matches(lastAny) and (not lane or (lane == "mss") == (lastAny.isMageScroll == true)) then
    Driver.lastCompleted = Driver.lastCompletedSum or Driver.lastCompletedMss
    if cleared == 0 then
      cleared = 1
    end
  end
  return cleared, lane
end

local function resetTradeState()
  Driver.tradeState = {
    open = false,
    offered = 0,
    closedAt = 0,
    printed = false,
  }
end
resetTradeState()

-- ==== Group, Visibility & Roster Scanning ====

local function safeBool(fn, ...)
  if not isFunc(fn) then
    return false
  end
  local ok, res = pcall(fn, ...)
  return not not (ok and not OS.IsSecret(res) and res)
end

local function isInRaid()
  return safeBool(IsInRaid)
end

local function isInGroup()
  return safeBool(IsInGroup)
end

local function numGroupMembers()
  if isFunc(GetNumGroupMembers) then
    local ok, count = pcall(GetNumGroupMembers)
    if ok and not OS.IsSecret(count) and type(count) == "number" and count >= 0 then
      return math.floor(count)
    end
  end
  return 0
end

local function isSameMapVisible(unit)
  if not unit or not safeBool(UnitIsVisible, unit) then
    return false
  end
  if isTable(C_Map) and isFunc(C_Map.GetBestMapForUnit) then
    local okP, playerMap = pcall(C_Map.GetBestMapForUnit, "player")
    local okU, unitMap = pcall(C_Map.GetBestMapForUnit, unit)
    playerMap = (okP and not OS.IsSecret(playerMap) and type(playerMap) == "number" and playerMap > 0) and playerMap or nil
    unitMap = (okU and not OS.IsSecret(unitMap) and type(unitMap) == "number" and unitMap > 0) and unitMap or nil
    if playerMap and unitMap and playerMap ~= unitMap then
      return false
    end
  end
  return true
end

local canInviteGroup
do
  local function safeGroupFlag(fn)
    if not isFunc(fn) then
      return false, false
    end
    local ok, val = pcall(fn)
    if not ok or OS.IsSecret(val) then
      return false, true
    end
    return not not val, false
  end

  canInviteGroup = function(requireGrouped)
    local inGroup, errGroup = safeGroupFlag(IsInGroup)
    local inRaid, errRaid = safeGroupFlag(IsInRaid)
    if errGroup or errRaid then
      return false
    end
    if not (inGroup or inRaid) then
      return not requireGrouped
    end
    return safeBool(UnitIsGroupLeader, "player") or safeBool(UnitIsGroupAssistant, "player")
  end
end

function Driver.CanInvite()
  return canInviteGroup(false)
end

local function inviteUnitRaw(target)
  local compact = OS.CompactTarget(target)
  if compact == "" then
    return false
  end
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Simulated invite to " .. OS.CleanName(compact) .. ".")
    return true
  end
  local inviteFn = (isTable(C_PartyInfo) and isFunc(C_PartyInfo.InviteUnit)) and C_PartyInfo.InviteUnit
    or (isFunc(InviteUnit) and InviteUnit or nil)
  if not inviteFn then
    return false
  end
  local ok, res = pcall(inviteFn, compact)
  return ok and not OS.IsSecret(res) and res ~= false
end

local function uninviteUnitFn()
  return isFunc(UninviteUnit) and UninviteUnit
    or (isTable(C_PartyInfo) and isFunc(C_PartyInfo.UninviteUnit) and C_PartyInfo.UninviteUnit or nil)
end

;(function()
  local function scanPrefix(prefix, maxIndex, targetKey)
    for idx = 1, maxIndex do
      local unit = prefix .. idx
      local unitKey = OS.UnitFullNameKey(unit)
      if unitKey and keysMatch(unitKey, targetKey) then
        return unit
      end
    end
  end

  function Driver.FindUnitToken(name)
    local targetKey = OS.Key(name)
    if targetKey == "" then
      return nil
    end
    if isInRaid() then
      local count = numGroupMembers()
      local unit = scanPrefix("raid", (count <= 0 or count > 40) and 40 or count, targetKey)
      if unit then
        return unit
      end
    end
    return scanPrefix("party", 4, targetKey)
  end
end)()

local function resolveUnitToken(entry)
  local info = lookupByKey(Driver.rosterKeys, entry.key)
  return (info and info.unit) or Driver.FindUnitToken(entry.rawRider or entry.rider)
end

local function expirePendingInvites()
  local now = OS.Now()
  local activeCount = 0
  local changed = false
  local pending = Driver.pendingInvites
  local queue = Driver.queue
  for key, expiresAt in pairs(pending) do
    if lookupByKey(Driver.rosterKeys, key) then
      pending[key] = nil
      if lastInvitedKey and keysMatch(lastInvitedKey, key) then
        lastInvitedKey = nil
      end
    elseif now >= expiresAt then
      pending[key] = nil
      if lastInvitedKey and keysMatch(lastInvitedKey, key) then
        lastInvitedKey = nil
      end
      for idx = 1, #queue do
        local entry = queue[idx]
        if keysMatch(entry.key, key) and entry.stage == "invited" then
          entry.stage = "accepted"
          entry._acceptedAt = now
          changed = true
        end
      end
    else
      activeCount = activeCount + 1
    end
  end
  return activeCount, changed
end

local function isDriveTabVisible()
  if Driver.state ~= "closed" then
    return true
  end
  local mw = OS.MainWindow
  return not not (mw and mw.activeTab == "drive" and mw.frame and isFunc(mw.frame.IsShown) and mw.frame:IsShown())
end

local function isDriverIdle()
  return Driver.state == "closed"
    and #Driver.queue == 0
    and next(Driver.pendingInvites) == nil
    and not isDriveTabVisible()
end

;(function()
  local function isUnitConnected(unit)
    return (not isFunc(UnitIsConnected)) or safeBool(UnitIsConnected, unit)
  end

  local function collectRosterSnapshot()
    local roster = {}
    if isInRaid() then
      for idx = 1, math.min(numGroupMembers(), 40) do
        local unit = "raid" .. idx
        local name = nil
        local online = true
        if isFunc(GetRaidRosterInfo) then
          local ok, memberName, _, _, _, _, _, _, isOnline = pcall(GetRaidRosterInfo, idx)
          if ok and not OS.IsSecret(memberName) and isString(memberName) and memberName ~= "" then
            name = memberName
            if not OS.IsSecret(isOnline) and isOnline ~= nil then
              online = not not isOnline
            else
              online = isUnitConnected(unit)
            end
          end
        end
        if not name then
          local _, fullName = OS.UnitFullNameKey(unit)
          if fullName then
            name = fullName
            online = isUnitConnected(unit)
          end
        end
        if name then
          local key = OS.Key(name)
          if key ~= "" then
            roster[key] = { unit = unit, name = OS.CleanName(name), online = online }
          end
        end
      end
    elseif isInGroup() then
      local playerName = OS.PlayerName()
      local playerKey = OS.Key(playerName)
      if playerKey ~= "" then
        roster[playerKey] = { unit = "player", name = playerName, online = true }
      end
      for idx = 1, 4 do
        local unit = "party" .. idx
        local key, fullName = OS.UnitFullNameKey(unit)
        if key and key ~= "" and fullName then
          roster[key] = { unit = unit, name = OS.CleanName(fullName), online = isUnitConnected(unit) }
        end
      end
    end
    return roster
  end

  -- Reconcile a non-test rider who is no longer in the group roster.
  -- Returns true when the entry was completed and removed from Driver.queue.
  local function reconcileMissingRider(entry, idx, stage, now)
    local isTerminalStage = stage == "paid" or stage == "arrived" or stage == "portal" or stage == "summon_accepted"
    local pendTrade = Driver._pendTrade
    local tradeState = Driver.tradeState
    local hasPendingTrade = pendTrade ~= nil
      and pendTrade.id == entry.id
      and now >= pendTrade.at
      and (now - pendTrade.at) <= (tradeState.open and 2 or 5)
      and (clampFloor(pendTrade.offered, 0) > 0 or clampFloor(entry.price, 0) == 0)
    local hasActiveTrade = tradeState.open
      and tradeState.reqId == entry.id
      and clampFloor(tradeState.offered, 0) > 0

    if not (entry._wasInGroup or stage == "joined" or stage == "summoning" or isTerminalStage or hasPendingTrade or hasActiveTrade) then
      return false
    end

    if isTerminalStage
      or isStrictTrue(entry.paid)
      or clampFloor(entry.paidAmount, 0) > 0
      or hasPendingTrade
      or hasActiveTrade
      or ((stage == "joined" or stage == "summoning") and (entry.adapterId == "whisper" or (entry._farAt and entry._nearAt)))
    then
      if isBillable(entry) then
        recordRideStats(entry)
      end
      cleanupEntry(entry, 1, 1)
      table.remove(Driver.queue, idx)
      recordCompleted(entry, now, true)
      return true
    elseif stage == "joined" then
      entry.stage = "accepted"
      entry._acceptedAt = now
      entry._wasInGroup = nil
    else
      entry._wasInGroup = nil
    end
    return false
  end

  function Driver.ScanRoster(suppressEmit)
    rosterDirty = false
    local prevRoster = Driver.rosterKeys
    local nextRoster = collectRosterSnapshot()
    Driver.rosterKeys = nextRoster

    local now = OS.Now()
    local _, expiredChanged = expirePendingInvites()
    local dirty = expiredChanged
    local queueChanged = expiredChanged and 1 or nil
    local hasOfflineRider = false

    for idx = #Driver.queue, 1, -1 do
      local entry = Driver.queue[idx]
      local prevInfo = lookupByKey(prevRoster, entry.key)
      local currInfo = lookupByKey(nextRoster, entry.key)
      local prevStage = entry.stage

      if (prevInfo and prevInfo.unit) ~= (currInfo and currInfo.unit)
        or (prevInfo and prevInfo.online) ~= (currInfo and currInfo.online)
      then
        dirty = true
      end

      if currInfo then
        entry._wasInGroup = true
        if isSameMapVisible(currInfo.unit) then
          entry._nearAt = entry._nearAt or (entry._farAt and now)
        else
          entry._farAt = entry._farAt or now
        end
        if entry.status == "accepted" and (prevStage == "invited" or prevStage == "accepted") then
          entry.stage = "joined"
          entry.qrExpiresAt = nil
          if prevStage == "invited" and not entry._testMode then
            sendEntryStage(entry, "ingroup")
          end
        end
      elseif not entry._testMode then
        if reconcileMissingRider(entry, idx, prevStage, now) then
          queueChanged = 1
          dirty = true
          entry = nil
        end
      end

      if entry then
        if entry.stage ~= prevStage then
          dirty = true
          queueChanged = 1
        end
        if not entry._testMode and currInfo and not currInfo.online and entry.stage ~= "arrived" and entry.stage ~= "paid" then
          entry.offlineSince = entry.offlineSince or now
          if now >= entry.offlineSince and (now - entry.offlineSince) >= 60 then
            cleanupEntry(entry)
            table.remove(Driver.queue, idx)
            queueChanged = 1
            dirty = true
          else
            hasOfflineRider = true
          end
        else
          entry.offlineSince = nil
        end
      end
    end

    if hasOfflineRider and not offlineTimerPending then
      offlineTimerPending = true
      OS.After(60, function()
        offlineTimerPending = false
        if #Driver.queue > 0 then
          Driver.ScanRoster()
        end
      end)
    end

    local seats = Driver.ComputeSeats()
    local canInv = canInviteGroup(false)
    if seats ~= lastSeats or canInv ~= lastCanInvite then
      lastSeats = seats
      lastCanInvite = canInv
      dirty = true
    end

    local crewChanged = isTable(driverCfg().crew) and Driver.SyncCrewStatuses(false, true, isDriveTabVisible()) or false
    if queueChanged then
      sendQueuePositions()
      evaluateAutoPause()
      broadcastShiftIfChanged()
    end
    if #Driver.queue > 0 and not OS.IsTestMode() and checkArrivalVisibility(true) then
      dirty = true
    end
    if #Driver.queue > 0 and not OS.IsTestMode() and Driver._PumpBgFree() then
      dirty = true
    end
    if not suppressEmit and (crewChanged or (dirty and (Driver.state ~= "closed" or #Driver.queue > 0 or queueChanged))) then
      emitChanged()
    end
    return nextRoster
  end
end)()

-- ==== Crew Management & Shift Broadcasting ====

local invalidateCrewCache
;(function()
  local lastExternalRefreshAt = 0
  local cacheAt = -1
  local cachedOnline = {}
  local cachedQueried = {}

  invalidateCrewCache = function()
    cacheAt = -1
    cachedOnline = {}
    cachedQueried = {}
  end

  function Driver.RequestCrewExternalRefresh()
    if OS.IsTestMode() then
      return false
    end
    OS.EnsureDB()
    if rosterDirty then
      Driver.ScanRoster(true)
    end
    local crew = driverCfg().crew
    if OS.IsSecret(crew) or not isTable(crew) or #crew == 0 then
      return false
    end
    local hasOutside = false
    for idx = 1, #crew do
      local key = OS.Key(crew[idx])
      if key ~= "" and not lookupByKey(Driver.rosterKeys, key) then
        hasOutside = true
        break
      end
    end
    if not hasOutside then
      return false
    end
    Driver.SyncCrewStatuses(false, true, true)
    local now = OS.Now()
    if lastExternalRefreshAt > 0 and (now - lastExternalRefreshAt) < 60 then
      return false
    end
    lastExternalRefreshAt = now
    if isTable(C_FriendList) and isFunc(C_FriendList.ShowFriends) then
      pcall(C_FriendList.ShowFriends)
    end
    if safeBool(IsInGuild) then
      local guildFn = (isTable(C_GuildInfo) and isFunc(C_GuildInfo.GuildRoster)) and C_GuildInfo.GuildRoster
        or (isFunc(GuildRoster) and GuildRoster or nil)
      if guildFn then
        pcall(guildFn)
      end
    end
    return true
  end

  local function queryExternalOnline(missingMap)
    local online = {}
    local remaining = 0
    for _ in pairs(missingMap) do
      remaining = remaining + 1
    end
    if remaining == 0 then
      return online
    end
    if isTable(C_FriendList) and isFunc(C_FriendList.GetFriendInfo) then
      for key, name in pairs(missingMap) do
        if not online[key] then
          local ok, info = pcall(C_FriendList.GetFriendInfo, name)
          if ok and not OS.IsSecret(info) and isTable(info) and not OS.IsSecret(info.connected) and info.connected == true then
            online[key] = true
            remaining = remaining - 1
          end
        end
      end
    end
    if remaining > 0 and safeBool(IsInGuild) and isFunc(GetNumGuildMembers) and isFunc(GetGuildRosterInfo) then
      local okCount, count = pcall(GetNumGuildMembers)
      if okCount and not OS.IsSecret(count) and type(count) == "number" and count > 0 then
        for idx = 1, math.min(math.floor(count), 1000) do
          local okRow, memberName, _, _, _, _, _, _, _, isOnline = pcall(GetGuildRosterInfo, idx)
          if okRow and not OS.IsSecret(isOnline) and isOnline == true and not OS.IsSecret(memberName) and isString(memberName) and memberName ~= "" then
            local memberKey = OS.Key(memberName)
            if missingMap[memberKey] and not online[memberKey] then
              online[memberKey] = true
              remaining = remaining - 1
              if remaining <= 0 then
                break
              end
            end
          end
        end
      end
    end
    return online
  end

  function Driver.SyncCrewStatuses(emitOnChange, useCache, allowExternal)
    OS.EnsureDB()
    local crew = driverCfg().crew
    if OS.IsSecret(crew) or not isTable(crew) or #crew == 0 then
      return false
    end
    local checkExternal = (allowExternal ~= false)
    local missingMap = {}
    local hasMissing = false
    if checkExternal then
      for idx = 1, #crew do
        local key = OS.Key(crew[idx])
        if key ~= "" and not lookupByKey(Driver.rosterKeys, key) then
          missingMap[key] = OS.CleanName(crew[idx])
          hasMissing = true
        end
      end
    end
    local externalOnline
    if hasMissing then
      local now = OS.Now()
      local cacheHit = useCache and cacheAt >= 0 and now >= cacheAt and (now - cacheAt) < 5
      if cacheHit then
        for key in pairs(missingMap) do
          if not cachedQueried[key] then
            cacheHit = false
            break
          end
        end
      end
      if cacheHit then
        externalOnline = cachedOnline
      else
        externalOnline = queryExternalOnline(missingMap)
        cacheAt = now
        cachedOnline = externalOnline
        cachedQueried = {}
        for key in pairs(missingMap) do
          cachedQueried[key] = true
        end
      end
    end
    local changed = false
    for idx = 1, #crew do
      local key = OS.Key(crew[idx])
      if key ~= "" then
        local rosterInfo = lookupByKey(Driver.rosterKeys, key)
        local status
        if rosterInfo then
          status = rosterInfo.online and "group" or "offline"
        elseif not checkExternal then
          status = (Driver.crewStatus[key] == "online") and "online" or "offline"
        else
          status = (externalOnline and externalOnline[key]) and "online" or "offline"
        end
        if Driver.crewStatus[key] ~= status then
          Driver.crewStatus[key] = status
          changed = true
        end
      end
    end
    if changed and emitOnChange then
      emitChanged()
    end
    return changed
  end
end)()

function Driver.ComputeSeats()
  local cfg = driverCfg()
  local mode = OS.Str(cfg.seatsMode, "auto"):lower()
  local inRaid = isInRaid()
  local inGroup = isInGroup()
  local pendingCount, expiredChanged = expirePendingInvites()
  if expiredChanged then
    OS.After(0, function()
      sendQueuePositions()
      evaluateAutoPause()
      broadcastShiftIfChanged()
      emitChanged()
    end)
  end
  local cap = (inRaid or (mode == "raid" and not inGroup)) and 40 or 5
  local current = 1
  if inRaid or inGroup then
    local memberCount = numGroupMembers()
    if memberCount > 0 then
      current = memberCount
    else
      local rosterCount = 0
      for _ in pairs(Driver.rosterKeys) do
        rosterCount = rosterCount + 1
      end
      current = math.max(1, rosterCount)
    end
  end
  if mode == "manual" then
    return math.max(0, math.min(clampFloor(cfg.seats, 3), cap - current))
  end
  return math.max(0, cap - current - pendingCount)
end

local broadcastShiftFull
local syncShiftAfterToggle
;(function()
  local cachedMapID, cachedX, cachedY = 0, 0, 0
  local lastShiftSig

  local function readCoordsCached()
    local now = OS.Now()
    if coordsCacheAt >= 0 and (now - coordsCacheAt) < 0.5 and now >= coordsCacheAt then
      return cachedMapID, cachedX, cachedY
    end
    local mapID, x, y = OS.Places.Coords()
    cachedMapID = mapID or 0
    cachedX = x or 0
    cachedY = y or 0
    coordsCacheAt = now
    return cachedMapID, cachedX, cachedY
  end

  local function gatherShiftFlags(cfg)
    cfg = cfg or driverCfg()
    local queueCount = 0
    local onlineCrew = 0
    local crew = cfg.crew
    for idx = 1, #Driver.queue do
      local entry = Driver.queue[idx]
      if not entry.isMageScroll and (entry.status == "pending" or entry.status == "accepted") then
        queueCount = queueCount + 1
      end
    end
    if not OS.IsSecret(crew) and isTable(crew) and #crew > 0 and next(Driver.rosterKeys) then
      local seen = {}
      for idx = 1, #crew do
        local key = OS.Key(crew[idx])
        if key ~= "" then
          local alt = OS.AltRealmlessKey(key)
          local info = not (OS.IsSelf(key) or (alt and OS.IsSelf(alt))) and lookupByKey(Driver.rosterKeys, key)
          if info and info.online and not (seen[info] or seen[key]) then
            seen[info] = 1
            seen[key] = 1
            seen[alt or key] = 1
            onlineCrew = onlineCrew + 1
          end
        end
      end
    end
    local seats = Driver.ComputeSeats()
    local state = Driver.state == "closed" and "offline" or Driver.state
    local warlockOpen = canWarlock(cfg)
    local resting = OS.PlayerIsResting()
    local canInv = canInviteGroup(false)
    local magePrice = clampFloor(cfg.mageScrollPrice, 0)
    local mageScroll = not not (isMageScrollEnabled(cfg) and resting and canInv and Driver.state == "open")
    local quickRide = not not (
      warlockOpen
      and cfg.acceptQuickRides == true
      and cfg.autoInvite ~= false
      and Driver.state == "open"
      and queueCount == 0
      and seats > 0
      and not OS.InCombat()
      and not OS.IsRestricted()
      and not OS.PlayerIsAFK()
      and not OS.PlayerIsDead()
      and not OS.PlayerInInstance()
      and not OS.PlayerOnTaxi()
      and canInv
    )
    return state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice, resting
  end

  local function buildShiftTable(cfg, state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice, resting)
    cfg = cfg or driverCfg()
    local mapID, x, y = readCoordsCached()
    return {
      name = OS.PlayerName(),
      dest = OS.Sanitize(cfg.dest or "Orgrimmar", 40),
      mapID = mapID,
      x = x,
      y = y,
      price = clampFloor(cfg.price, 0),
      seats = seats,
      queue = queueCount,
      state = state,
      faction = OS.PlayerFaction(),
      note = OS.Sanitize(cfg.note or "", 48),
      realm = OS.PlayerRealm(),
      quickRide = quickRide,
      onlineCrew = onlineCrew or 0,
      warlockOpen = warlockOpen,
      mageScroll = mageScroll,
      magePrice = magePrice or 0,
      resting = resting,
    }
  end

  function Driver.GetShift()
    local cfg = driverCfg()
    local state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice, resting = gatherShiftFlags(cfg)
    return buildShiftTable(cfg, state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice, resting)
  end

  function Driver.IsBroadcasting()
    return Driver.state ~= "closed"
  end

  local function shiftSignature(state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice)
    local host = OS.AdapterHost
    if host and isFunc(host.IsEnabled)
      and not host.IsEnabled("native")
      and not host.IsEnabled("wuber")
      and not host.IsEnabled("wyft")
    then
      return tostring(state) .. "|" .. tostring((seats or 0) > 0) .. "|" .. tostring(warlockOpen)
    end
    return tostring(state) .. "|" .. tostring(quickRide) .. "|" .. tostring(queueCount) .. "|"
      .. tostring(seats) .. "|" .. tostring(onlineCrew or 0) .. "|" .. tostring(warlockOpen) .. "|"
      .. tostring(mageScroll) .. "|" .. tostring(magePrice or 0)
  end

  broadcastShiftFull = function(shiftOrReset)
    if shiftOrReset == false then
      lastShiftSig = nil
      return
    end
    local shift = shiftOrReset or Driver.GetShift()
    lastShiftSig = shiftSignature(
      shift.state, shift.quickRide, shift.queue, shift.seats,
      shift.onlineCrew, shift.warlockOpen, shift.mageScroll, shift.magePrice
    )
    OS.AdapterHost.BroadcastShift(shift)
    return shift
  end

  broadcastShiftIfChanged = function()
    if not Driver.IsBroadcasting() then
      lastShiftSig = nil
      return false
    end
    local cfg = driverCfg()
    local state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice, resting = gatherShiftFlags(cfg)
    local sig = shiftSignature(state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice)
    if sig == lastShiftSig then
      return false
    end
    lastShiftSig = sig
    OS.AdapterHost.BroadcastShift(
      buildShiftTable(cfg, state, quickRide, queueCount, seats, onlineCrew, warlockOpen, mageScroll, magePrice, resting)
    )
    return true
  end

  syncShiftAfterToggle = function(cfg, forceFull)
    if Driver.IsBroadcasting() then
      if cfg and not canWarlock(cfg) and not isMageScrollEnabled(cfg) then
        OS.Print("Shift closed (both Warlock Summons and MageSS are off).")
        Driver.Close()
        return true
      end
      local prevSig = lastShiftSig
      evaluateAutoPause()
      if Driver.IsBroadcasting() and lastShiftSig == prevSig then
        if forceFull then
          broadcastShiftFull()
        else
          broadcastShiftIfChanged()
        end
      end
    end
    emitChanged()
    return true
  end
end)()

function Driver.SetAutoInvite(enabled)
  OS.EnsureDB()
  enabled = not not enabled
  driverCfg().autoInvite = enabled
  if not enabled and driverCfg().acceptQuickRides == true then
    driverCfg().acceptQuickRides = false
    OS.Print("Quick Ride turned off (Auto-Invite is off).")
    if Driver.IsBroadcasting() then
      broadcastShiftFull()
    end
  else
    broadcastShiftIfChanged()
  end
  emitChanged()
  return true
end

function Driver.SetAcceptQuickRides(enabled)
  OS.EnsureDB()
  enabled = not not enabled
  if enabled and not OS.IsQuickRideEligible() then
    driverCfg().acceptQuickRides = false
    emitChanged()
    return false, "not_eligible"
  end
  if enabled and driverCfg().autoInvite == false then
    driverCfg().acceptQuickRides = false
    OS.Print("Auto-invite must be enabled to turn on Quick Ride.")
    emitChanged()
    return false, "auto_invite_off"
  end
  driverCfg().acceptQuickRides = enabled
  if Driver.IsBroadcasting() then
    broadcastShiftFull()
  end
  emitChanged()
  return true
end

local function resetAllReachProofs()
  local host = OS.AdapterHost
  if not host then
    return
  end
  for _, adapterId in ipairs({ "wuber", "wyft", "native", "sumunion" }) do
    local adapter = host.Get(adapterId)
    if adapter and isFunc(adapter.ResetReachProofs) then
      adapter.ResetReachProofs()
    end
  end
end

function Driver.NoteRiderAsk()
  if Driver.IsBroadcasting() then
    Driver.lastRiderAskAt = OS.Now()
  end
end

-- ==== Declines, Shift Controls & Auto-Pause ====

local recentAutoInviteAt = {}

local function pruneTimestampMap(map, ttl, now)
  now = now or OS.Now()
  local count = 0
  for key, ts in pairs(map) do
    if type(ts) ~= "number" or now < ts or (now - ts) >= ttl then
      map[key] = nil
    else
      count = count + 1
    end
  end
  if count > 200 then
    for key in pairs(map) do
      map[key] = nil
      count = count - 1
      if count <= 200 then
        break
      end
    end
  end
end

local cancelPendingDecline
local flushPendingDeclines
local sendDeclineWithRetry
;(function()
  local perRiderThrottle = {}
  local globalDeclineTimes = {}
  local pendingDeclines = {}

  function Driver.HasPendingDeclines()
    return #pendingDeclines > 0
  end

  cancelPendingDecline = function(reqId)
    for idx = #pendingDeclines, 1, -1 do
      if pendingDeclines[idx][3] == reqId then
        table.remove(pendingDeclines, idx)
      end
    end
  end

  flushPendingDeclines = function()
    if #pendingDeclines == 0 or OS.IsRestricted() then
      return
    end
    local now = OS.Now()
    local batch = pendingDeclines
    local retry = {}
    pendingDeclines = {}
    for idx = 1, #batch do
      local item = batch[idx]
      if now >= item[5] and (now - item[5]) < 30
        and not OS.AdapterHost.SendDecline(item[1], item[2], item[3], item[4])
      then
        retry[#retry + 1] = item
      end
    end
    for idx = 1, #retry do
      if #pendingDeclines < 25 then
        pendingDeclines[#pendingDeclines + 1] = retry[idx]
      end
    end
  end

  sendDeclineWithRetry = function(adapterId, rider, reqId, reason, applyThrottle)
    if not supportsQueueProtocol(adapterId) then
      return false
    end
    local now = OS.Now()
    if applyThrottle then
      local riderKey = OS.Key(rider)
      if riderKey ~= "" and perRiderThrottle[riderKey] and now >= perRiderThrottle[riderKey] and (now - perRiderThrottle[riderKey]) < 5 then
        return false, "throttled"
      end
      local writeIdx = 1
      for idx = 1, #globalDeclineTimes do
        if now >= globalDeclineTimes[idx] and (now - globalDeclineTimes[idx]) < 10 then
          globalDeclineTimes[writeIdx] = globalDeclineTimes[idx]
          writeIdx = writeIdx + 1
        end
      end
      for idx = writeIdx, #globalDeclineTimes do
        globalDeclineTimes[idx] = nil
      end
      if #globalDeclineTimes >= 10 then
        return false, "throttled"
      end
      if riderKey ~= "" then
        perRiderThrottle[riderKey] = now
        pruneTimestampMap(perRiderThrottle, 5, now)
      end
      globalDeclineTimes[#globalDeclineTimes + 1] = now
    end
    local ok, err = OS.AdapterHost.SendDecline(adapterId, rider, reqId, reason)
    if not ok and (err == "restricted" or err == "throttle") and reason ~= "timeout" then
      local writeIdx = 1
      for idx = 1, #pendingDeclines do
        local item = pendingDeclines[idx]
        if now >= item[5] and (now - item[5]) < 30 then
          pendingDeclines[writeIdx] = item
          writeIdx = writeIdx + 1
        end
      end
      for idx = writeIdx, #pendingDeclines do
        pendingDeclines[idx] = nil
      end
      for idx = 1, #pendingDeclines do
        if pendingDeclines[idx][3] == reqId then
          return ok, err
        end
      end
      if #pendingDeclines >= 25 then
        table.remove(pendingDeclines, 1)
      end
      pendingDeclines[#pendingDeclines + 1] = { adapterId, rider, reqId, reason, now }
    end
    return ok, err
  end
end)()

local function broadcastAndEmit()
  if Driver.IsBroadcasting() then
    broadcastShiftFull()
  end
  emitChanged()
end

local function declineAllQueued()
  for idx = 1, #Driver.queue do
    local entry = Driver.queue[idx]
    if entry then
      if isBillable(entry) then
        recordRideStats(entry)
      else
        if entry.adapterId == "sumunion" then
          cancelUnionPending(entry.rawRider or entry.rider or entry.key)
        end
        sendDeclineWithRetry(entry.adapterId, entry.rawRider or entry.rider, entry.id, "closed")
      end
    end
  end
end

function Driver.Open(dest, price, seats, note)
  OS.EnsureDB()
  local cfg = OS.db.driver
  if not canWarlock(cfg) and not isMageScrollEnabled(cfg) then
    OS.Print(
      OS.IsQuickRideEligible()
      and "Enable Warlock Summons or MageSS (Mage Scroll Service) in Drive Setup first."
      or "Warlock Summons require a Warlock (level 20+). Enable MageSS (Mage Scroll Service) to host Resting Mages."
    )
    return "closed"
  end
  if not canWarlock(cfg) and isMageScrollEnabled(cfg) and not canInviteGroup(false) then
    printError("Only the party leader (or solo) can start MageSS.")
    return "closed"
  end
  if dest and OS.Sanitize(dest, 40) ~= "" then
    cfg.dest = OS.Places.Normalize(dest)
  end
  if price ~= nil then
    cfg.price = clampFloor(price, cfg.price)
  end
  if seats ~= nil then
    cfg.seats = math.min(39, clampFloor(seats, cfg.seats))
  end
  if note ~= nil then
    cfg.note = OS.Sanitize(note, 48)
  end
  Driver.FlushStatsTime()
  Driver._openSince = nil
  Driver.manualPause = false
  Driver.manualPauseReason = nil
  Driver.autoPausedReason = nil
  Driver.pauseReason = nil
  Driver.lastRiderAskAt = 0
  Driver.lastSummonCastAt = 0
  Driver.lastSummonFailAt = 0
  coordsCacheAt = -1
  Driver.lastSummonCastStage = nil
  lastShardCount = nil
  lastSeats = nil
  lastCanInvite = nil
  resetAllReachProofs()
  Driver.state = "open"
  do
    local native = OS.AdapterHost and OS.AdapterHost.Get("native")
    if native and isFunc(native.ResetWalk) then
      native.ResetWalk(false)
    end
  end
  if canWarlock(cfg) then
    for _, adapterId in ipairs({ "wuber", "wyft" }) do
      local adapter = OS.AdapterHost and OS.AdapterHost.Get(adapterId)
      if adapter and isFunc(adapter.ResetWalk) then
        adapter.ResetWalk()
      end
    end
  end
  Driver.ScanRoster(true)
  if not evaluateAutoPause() then
    if canWarlock(cfg) or (OS.PlayerIsResting() and canInviteGroup(false)) then
      Driver._openSince = OS.Now()
    end
    broadcastShiftFull()
  end
  if OS.IsTestMode() and OS.TestMode and isFunc(OS.TestMode.OnDriverOpen) then
    OS.TestMode.OnDriverOpen()
  end
  emitChanged()
  return Driver.state
end

function Driver.Pause(reason)
  if Driver.state == "closed" then
    return Driver.state
  end
  Driver.FlushStatsTime()
  Driver._openSince = nil
  Driver.state = "paused"
  Driver.manualPause = true
  Driver.manualPauseReason = reason or "manual"
  Driver.pauseReason = Driver.manualPauseReason
  broadcastShiftFull()
  emitChanged()
  return Driver.state
end

function Driver.Resume()
  if Driver.state == "closed" then
    return Driver.state
  end
  Driver.FlushStatsTime()
  Driver.state = "open"
  Driver.manualPause = false
  Driver._openSince = nil
  Driver.manualPauseReason = nil
  Driver.pauseReason = nil
  lastShardCount = nil
  if not evaluateAutoPause() then
    if canWarlock(driverCfg()) or (OS.PlayerIsResting() and canInviteGroup(false)) then
      Driver._openSince = OS.Now()
    end
    broadcastShiftFull()
  end
  emitChanged()
  return Driver.state
end

function Driver.Close()
  if Driver.state == "closed" then
    Driver._bgKick = {}
    Driver._openSince = nil
    Driver._pendTrade = nil
    Driver.DismissCompleted()
    return Driver.state
  end
  Driver.FlushStatsTime()
  Driver._openSince = nil
  local shift = Driver.GetShift()
  declineAllQueued()
  Driver.queue = {}
  Driver.pendingInvites = {}
  Driver._bgKick = {}
  clearCompletedSlots()
  Driver.pendingSummonAt = 0
  Driver.lastSummonCastAt = 0
  Driver.lastRiderAskAt = 0
  Driver.lastSummonFailAt = 0
  Driver.pendingSummonReqId = nil
  Driver.castingReqId = nil
  Driver.lastSummonCastStage = nil
  resetAllReachProofs()
  resetTradeState()
  Driver._atAsked = nil
  Driver._pendTrade = nil
  Driver.state = "closed"
  Driver.manualPause = false
  Driver.pauseReason = nil
  Driver.manualPauseReason = nil
  Driver.autoPausedReason = nil
  broadcastShiftFull(false)
  coordsCacheAt = -1
  lastShardCount = nil
  lastSeats = nil
  lastCanInvite = nil
  lastInvitedKey = nil
  pruneTimestampMap(recentAutoInviteAt, 60)
  OS.AdapterHost.CloseShift(shift)
  emitChanged()
  return Driver.state
end

function Driver.SetPrice(price)
  OS.EnsureDB()
  local cfg = driverCfg()
  local copper = clampFloor(price, 0)
  if cfg.price ~= copper then
    cfg.price = copper
    broadcastAndEmit()
  else
    emitChanged()
  end
end

function Driver.SetWarlockEnabled(enabled)
  OS.EnsureDB()
  local cfg = driverCfg()
  local flag = not not enabled
  local wasOpen = canWarlock(cfg)
  cfg.warlockEnabled = flag
  if wasOpen == canWarlock(cfg) then
    emitChanged()
    return true
  end
  return syncShiftAfterToggle(cfg, 1)
end

function Driver.SetMageScrollEnabled(enabled)
  OS.EnsureDB()
  local cfg = driverCfg()
  local flag = not not enabled
  if flag and not canInviteGroup(false) then
    printError("Only the party leader (or solo) can enable MageSS.")
    emitChanged()
    return false, "not_leader"
  end
  if isMageScrollEnabled(cfg) == flag then
    cfg.mageScrollEnabled = flag
    emitChanged()
    return true
  end
  cfg.mageScrollEnabled = flag
  return syncShiftAfterToggle(cfg, 1)
end

function Driver.SetMageScrollPrice(price)
  OS.EnsureDB()
  local cfg = driverCfg()
  local copper = clampFloor(price, 0)
  if clampFloor(cfg.mageScrollPrice, 0) ~= copper or cfg.mageScrollPrice == nil then
    cfg.mageScrollPrice = copper
    return syncShiftAfterToggle(nil, 1)
  end
  emitChanged()
  return true
end

function Driver.SetSeats(seats)
  OS.EnsureDB()
  driverCfg().seats = math.min(39, clampFloor(seats, 3))
  broadcastShiftIfChanged()
  emitChanged()
end

function Driver.SetSeatsMode(mode)
  OS.EnsureDB()
  local norm = OS.Str(mode, "auto"):lower()
  driverCfg().seatsMode = (norm == "auto" or norm == "raid" or norm == "manual") and norm or "auto"
  broadcastShiftIfChanged()
  emitChanged()
end

function Driver.SetHudLayout(layout)
  OS.EnsureDB()
  layout = (layout == "split") and "split" or "allinone"
  driverCfg().hudLayout = layout
  if layout == "allinone" then
    for idx = #Driver.queue, 1, -1 do
      local entry = Driver.queue[idx]
      if Driver._IsBgFree(entry) and entry.stage == "arrived" then
        Driver._FinishBgFree(entry)
      end
    end
    Driver._PumpBgFree()
  end
  emitChanged()
  return layout
end

function Driver.UpdateShiftFields(dest, price, note)
  OS.EnsureDB()
  local cfg = OS.db.driver
  local changed = false
  if dest ~= nil then
    local cleanDest = OS.Sanitize(dest, 40)
    if cleanDest ~= "" then
      local norm = OS.Places.Normalize(cleanDest)
      if norm ~= "" and cfg.dest ~= norm then
        cfg.dest = norm
        changed = true
      end
    end
  end
  if price ~= nil then
    local copper = clampFloor(price, 0)
    if cfg.price ~= copper then
      cfg.price = copper
      changed = true
    end
  end
  if note ~= nil then
    local cleanNote = OS.Sanitize(note, 48)
    if (cfg.note or "") ~= cleanNote then
      cfg.note = cleanNote
      changed = true
    end
  end
  if changed then
    broadcastAndEmit()
  end
  return changed
end

evaluateAutoPause = function()
  if Driver.state == "closed" then
    Driver._openSince = nil
    return false
  end
  local cfg = driverCfg()
  local warlockOpen = canWarlock(cfg)
  if not cfg.autoPause then
    local notLeader = not warlockOpen and isMageScrollEnabled(cfg) and not canInviteGroup(false)
    Driver.autoPausedReason = notLeader and "not_leader" or nil
    if Driver.manualPause then
      if Driver.state == "open" then
        Driver.FlushStatsTime()
      end
      Driver._openSince = nil
      Driver.state = "paused"
      Driver.pauseReason = Driver.manualPauseReason or "manual"
      return true
    end
    if notLeader then
      if Driver.state == "open" then
        Driver.FlushStatsTime()
      end
      Driver._openSince = nil
      if Driver.state ~= "paused" or Driver.pauseReason ~= "not_leader" then
        Driver.state = "paused"
        Driver.pauseReason = "not_leader"
        broadcastShiftFull()
        emitChanged()
      end
      return true
    end
    local activeForStats = warlockOpen or OS.PlayerIsResting()
    if Driver.state == "paused" then
      Driver.state = "open"
      Driver.pauseReason = nil
      Driver._openSince = activeForStats and OS.Now() or nil
      broadcastShiftFull()
      emitChanged()
    elseif not activeForStats then
      Driver.FlushStatsTime()
      Driver._openSince = nil
    elseif Driver._openSince == nil then
      Driver._openSince = OS.Now()
    end
    return false
  end

  local restricted, restrictedReason = OS.IsRestricted()
  local reason
  if OS.PlayerIsDead() then
    reason = "dead"
  elseif restricted and not (restrictedReason == "combat" and cfg.holdInCombat) then
    reason = restrictedReason or "combat"
  elseif OS.PlayerInInstance() then
    reason = "instance"
  elseif OS.PlayerOnTaxi() then
    reason = "taxi"
  elseif OS.PlayerIsAFK() then
    reason = "afk"
  elseif warlockOpen then
    local minShards = clampFloor(cfg.minShards, 1)
    local reservedShards = 0
    for idx = 1, #Driver.queue do
      local entry = Driver.queue[idx]
      if not entry.isMageScroll and (entry.stage == "invited" or entry.stage == "joined" or entry.stage == "summoning") then
        reservedShards = reservedShards + 1
      end
    end
    local shards = OS.ShardCount()
    lastShardCount = shards
    if (shards - reservedShards) < math.max(1, minShards) then
      reason = "shards"
    end
  elseif not canInviteGroup(false) then
    reason = "not_leader"
  elseif not OS.PlayerIsResting() then
    reason = "not_resting"
  end

  Driver.autoPausedReason = reason
  local effectiveReason = Driver.manualPause and (Driver.manualPauseReason or "manual") or reason
  if effectiveReason then
    if Driver.state == "open" then
      Driver.FlushStatsTime()
    end
    Driver._openSince = nil
    if Driver.state ~= "paused" or Driver.pauseReason ~= effectiveReason then
      Driver.state = "paused"
      Driver.pauseReason = effectiveReason
      broadcastShiftFull()
      emitChanged()
    end
    return true
  elseif Driver.state == "paused" then
    Driver.state = "open"
    Driver._openSince = OS.Now()
    Driver.pauseReason = nil
    broadcastShiftFull()
    emitChanged()
  end
  return false
end
Driver.EvaluateAutoPause = evaluateAutoPause

function Driver.CrewList()
  OS.EnsureDB()
  if rosterDirty then
    Driver.ScanRoster(true)
  end
  local crew = driverCfg().crew
  local out = {}
  if OS.IsSecret(crew) or not isTable(crew) then
    return out
  end
  for idx = 1, #crew do
    local name = crew[idx]
    out[idx] = { name = name, status = Driver.crewStatus[OS.Key(name)] or "offline" }
  end
  return out
end

function Driver.AddCrew(name)
  OS.EnsureDB()
  local clean = OS.CleanName(name)
  local key = OS.Key(name)
  local crew = driverCfg().crew
  if key == "" then
    return false, "empty"
  end
  if OS.IsSelf(name) then
    return false, "self"
  end
  for idx = 1, #crew do
    if keysMatch(OS.Key(crew[idx]), key) then
      return false, "duplicate"
    end
  end
  if #crew >= 3 then
    return false, "max"
  end
  crew[#crew + 1] = clean
  invalidateCrewCache()
  Driver.SyncCrewStatuses(false, true, true)
  broadcastShiftIfChanged()
  emitChanged()
  return true
end

function Driver.RemoveCrew(name)
  OS.EnsureDB()
  local key = OS.Key(name)
  local crew = driverCfg().crew
  for idx = #crew, 1, -1 do
    if keysMatch(OS.Key(crew[idx]), key) then
      table.remove(crew, idx)
      Driver.crewStatus[key] = nil
      invalidateCrewCache()
      broadcastShiftIfChanged()
      emitChanged()
      return true
    end
  end
  return false
end

function Driver.InviteCrew()
  if OS.IsRestricted() then
    return 0, "restricted"
  end
  if not canInviteGroup(false) then
    OS.Print("Only the party/raid leader or assistant can invite crew.")
    return 0, "not_leader"
  end
  OS.EnsureDB()
  if rosterDirty then
    Driver.ScanRoster(true)
  end
  local crew = driverCfg().crew
  local selfKey = OS.Key(OS.PlayerName())
  local invited = 0
  if OS.IsSecret(crew) or not isTable(crew) then
    return 0
  end
  for idx = 1, #crew do
    if Driver.ComputeSeats() <= 0 then
      break
    end
    local member = crew[idx]
    local key = OS.Key(member)
    if key ~= ""
      and key ~= selfKey
      and not OS.IsSelf(member)
      and not lookupByKey(Driver.rosterKeys, key)
      and not lookupByKey(Driver.pendingInvites, key)
      and inviteUnitRaw(member)
    then
      Driver.pendingInvites[key] = OS.Now() + 60
      lastInvitedKey = key
      invited = invited + 1
    end
  end
  if invited > 0 then
    broadcastShiftIfChanged()
    emitChanged()
  end
  return invited
end

-- ==== Queue Progression, Background Free MageSS & Actions ====

local function findEntryById(reqId)
  for idx = 1, #Driver.queue do
    if Driver.queue[idx].id == reqId then
      return Driver.queue[idx], idx
    end
  end
  return nil, nil
end

local function resolveTargetOrFirst(reqId)
  if reqId ~= nil then
    return findEntryById(reqId)
  end
  return Driver.queue[1]
end

sendQueuePositions = function(isPeriodic)
  local pos = 0
  local now = OS.Now()
  for idx = 1, #Driver.queue do
    local entry = Driver.queue[idx]
    if (entry.status == "pending" or entry.status == "accepted")
      and (entry.stage == "queued" or entry.stage == "accepted")
    then
      pos = pos + 1
      if supportsQueueProtocol(entry.adapterId)
        and not (entry.isQuickRide and entry.stage == "queued")
        and (not isPeriodic or entry._lastPPos ~= pos or (now - (entry._lastPAt or 0)) >= 60)
      then
        if OS.AdapterHost.SendQueuePos(entry.adapterId, entry.rawRider or entry.rider, entry.id, pos, pos * 45, not not isPeriodic) then
          entry._lastPPos = pos
          entry._lastPAt = now
        end
      end
    end
  end
end

;(function()
  local function qualifyFullName(name)
    local full = OS.FullName(name)
    local realm = OS.PlayerRealm()
    return (full ~= "" and not full:find("-", 1, true) and realm ~= "" and realm ~= "Unknown")
      and (full .. "-" .. realm) or full
  end

  local function buildCrewFullNames()
    local list = {}
    local crew = driverCfg().crew
    if not OS.IsSecret(crew) and isTable(crew) then
      for idx = 1, #crew do
        list[idx] = qualifyFullName(crew[idx])
      end
    end
    return list
  end

  sendEntryStage = function(entry, stage)
    return (not supportsQueueProtocol(entry.adapterId))
      or OS.AdapterHost.SendStage(
        entry.adapterId,
        entry.rawRider or entry.rider,
        entry.id,
        stage,
        qualifyFullName(OS.PlayerName()),
        buildCrewFullNames()
      )
  end
end)()

local function markArrived(entry, suppressStage)
  if not entry or entry.status ~= "accepted" or entry.stage == "arrived" or entry.stage == "paid" then
    return false
  end
  if Driver._IsBgFree(entry) then
    return Driver._FinishBgFree(entry)
  end
  local alreadyPaid = isStrictTrue(entry.paid)
  entry.stage = alreadyPaid and "paid" or "arrived"
  if entry.stage == "paid" or not suppressStage then
    sendEntryStage(entry, entry.stage)
  end
  if not alreadyPaid then
    OS.PlayAlert("arrived")
  end
  if entry.stage == "arrived" then
    entry._arrivedAt = entry._arrivedAt or OS.Now()
    if clampFloor(entry.price, 0) > 0 and not OS.IsTestMode() then
      OS.After(1.05, Driver.PumpAutoTrade)
    end
  end
  evaluateAutoPause()
  return true
end

checkArrivalVisibility = function(suppressEmit)
  if OS.IsTestMode() or #Driver.queue == 0 then
    return false
  end
  local changed = false
  for idx = #Driver.queue, 1, -1 do
    local entry = Driver.queue[idx]
    local stage = entry and entry.stage
    if entry and entry.status == "accepted" and (
      stage == "portal"
      or (stage == "summon_accepted" and (not entry.isMageScroll or entry._farAt ~= nil))
      or (stage == "summoning" and Driver.castingReqId ~= entry.id)
      or (entry.isMageScroll and stage == "joined" and entry._farAt ~= nil)
    ) then
      local unit = resolveUnitToken(entry)
      if unit and isSameMapVisible(unit) and markArrived(entry) then
        changed = true
      end
    end
  end
  if changed and not suppressEmit then
    emitChanged()
  end
  return changed
end

cleanupEntry = function(entry, clearCooldown, keepOpenTrade)
  if not entry then
    return
  end
  entry.qrExpiresAt = nil
  if entry.adapterId == "sumunion" then
    cancelUnionPending(entry.rawRider or entry.rider or entry.key)
  end
  if entry.key then
    clearPendingInvite(entry.key)
    if clearCooldown then
      recentAutoInviteAt[entry.key] = nil
      local alt = OS.AltRealmlessKey(entry.key)
      if alt then
        recentAutoInviteAt[alt] = nil
      end
    end
  end
  if Driver.pendingSummonReqId == entry.id then
    Driver.pendingSummonAt = 0
    Driver.pendingSummonReqId = nil
  end
  if Driver.castingReqId == entry.id then
    Driver.castingReqId = nil
  end
  if Driver.tradeState.reqId == entry.id and not (keepOpenTrade and Driver.tradeState.open) then
    Driver.tradeState.reqId = nil
    Driver.tradeState.entry = nil
  end
  if not keepOpenTrade and Driver._pendTrade and Driver._pendTrade.id == entry.id then
    Driver._pendTrade = nil
  end
  if Driver._atAsked and Driver._atAsked.id == entry.id then
    Driver._atAsked = nil
  end
end

local function declineAndRemove(entry, idx, reason)
  sendDeclineWithRetry(entry.adapterId, entry.rawRider or entry.rider, entry.id, reason, false)
  cleanupEntry(entry)
  table.remove(Driver.queue, idx)
end

function Driver.EvictAdapterQueue(adapterId)
  if not isString(adapterId) or adapterId == "" or #Driver.queue == 0 then
    return 0
  end
  local targetAdapter = adapterId:lower()
  local removed = 0
  for idx = #Driver.queue, 1, -1 do
    local entry = Driver.queue[idx]
    if entry and entry.adapterId == targetAdapter and entry.stage ~= "arrived" and entry.stage ~= "paid" then
      declineAndRemove(entry, idx, "closed")
      removed = removed + 1
    end
  end
  if removed > 0 then
    sendQueuePositions()
    evaluateAutoPause()
    broadcastShiftIfChanged()
    emitChanged()
  end
  return removed
end

local function completeOrDropEntry(entry, idx, completedAt, clearCooldown)
  cleanupEntry(entry, completedAt or clearCooldown, completedAt)
  table.remove(Driver.queue, idx)
  if completedAt then
    recordCompleted(entry, completedAt)
  end
  pruneTimestampMap(recentAutoInviteAt, 60)
  sendQueuePositions()
  evaluateAutoPause()
  broadcastShiftIfChanged()
  emitChanged()
end

function Driver._IsBgFree(entry)
  return not not (
    entry
    and entry.isMageScroll == true
    and clampFloor(entry.price, 0) <= 0
    and driverCfg().hudLayout ~= "split"
  )
end

function Driver._FlushBgKick()
  if not Driver._bgKick then
    return
  end
  local now = OS.Now()
  local cfg = driverCfg()
  for key, info in pairs(Driver._bgKick) do
    if OS.IsTestMode() or cfg.autoKickAfterThanks == false or not isTable(info) then
      Driver._bgKick[key] = nil
    elseif now >= info.due then
      if (now - info.due) > 60 then
        Driver._bgKick[key] = nil
      elseif not OS.InCombat() and not OS.IsRestricted() then
        Driver._bgKick[key] = nil
        local unit = Driver.FindUnitToken(info.raw)
        if unit and not OS.IsSelf(info.raw) and canInviteGroup(true) then
          local protected = false
          local crew = cfg.crew
          if not OS.IsSecret(crew) and isTable(crew) then
            for idx = 1, #crew do
              if keysMatch(OS.Key(crew[idx]), key) then
                protected = true
                break
              end
            end
          end
          if not protected then
            for idx = 1, #Driver.queue do
              if keysMatch(Driver.queue[idx].key, key) then
                protected = true
                break
              end
            end
          end
          if not protected then
            local kickFn = uninviteUnitFn()
            local target = OS.CompactTarget(info.raw)
            if kickFn and target ~= "" then
              pcall(kickFn, target)
            end
          end
        end
      end
    end
  end
end

function Driver._FinishBgFree(entry)
  if not entry then
    return false
  end
  local rec, idx = findEntryById(entry.id)
  if not rec then
    return false
  end
  rec.stage = "arrived"
  if supportsQueueProtocol(rec.adapterId) then
    OS.AdapterHost.SendStage(rec.adapterId, rec.rawRider or rec.rider, rec.id, "done")
  end
  recordRideStats(rec)
  local key = rec.key
  local raw = rec.rawRider or rec.rider
  local riderName = rec.rider
  completeOrDropEntry(rec, idx, OS.Now())
  OS.Print(riderName .. " arrived via free MageSS (finished automatically).")
  if not OS.IsTestMode() and driverCfg().autoKickAfterThanks ~= false and key and key ~= "" then
    Driver._bgKick[key] = { raw = raw, due = OS.Now() + 8 }
    OS.After(8, function()
      Driver._FlushBgKick()
    end)
  end
  return true
end

function Driver._PumpBgFree()
  if Driver.state ~= "open"
    or OS.IsTestMode()
    or OS.InCombat()
    or OS.IsRestricted()
    or OS.PlayerInInstance()
    or OS.PlayerOnTaxi()
    or OS.PlayerIsDead()
    or not OS.PlayerIsResting()
    or not canInviteGroup(false)
    or driverCfg().hudLayout == "split"
  then
    return false
  end
  local now = OS.Now()
  for idx = 1, #Driver.queue do
    local entry = Driver.queue[idx]
    if Driver._IsBgFree(entry)
      and not entry._testMode
      and (
        (entry.status == "pending" and entry.stage == "queued")
        or (entry.status == "accepted" and entry.stage == "accepted" and now - (entry._acceptedAt or 0) >= 10)
      )
    then
      local lastAt = lookupByKey(recentAutoInviteAt, entry.key)
      if not (lastAt and (now - lastAt) < 60) then
        if lookupByKey(Driver.rosterKeys, entry.key)
          or Driver.ComputeSeats() > (Driver.HasPendingQuickRide() and 1 or 0)
        then
          recentAutoInviteAt[entry.key] = now
          pruneTimestampMap(recentAutoInviteAt, 60, now)
          Driver.OnInviteClicked(entry.id, true)
          return true
        end
      end
    end
  end
  return false
end

local function rejectIfNotRestingMage(entry)
  if not (entry and entry.isMageScroll and not OS.PlayerIsResting()) then
    return false
  end
  printError("You are not resting, to invite mage for scroll service, please make sure you are in a City or Inn")
  return true
end

function Driver.AcceptById(reqId, suppressRefresh)
  local entry = findEntryById(reqId)
  if not entry then
    return false, "no_entry"
  end
  if not OS.IsTestMode() and (OS.InCombat() or OS.IsRestricted()) then
    return false, "restricted"
  end
  if rejectIfNotRestingMage(entry) then
    return false, "not_resting"
  end
  if not lookupByKey(Driver.rosterKeys, entry.key) then
    if not canInviteGroup(false) then
      return false, "not_leader"
    end
    if (Driver.ComputeSeats() + (lookupByKey(Driver.pendingInvites, entry.key) and 1 or 0)) <= 0 then
      return false, "full"
    end
  end
  local wasPending = (entry.status == "pending")
  local price = clampFloor(
    (entry.isQuickRide or entry.isMageScroll) and entry.price or (driverCfg().price or entry.price),
    entry.price
  )
  if supportsQueueProtocol(entry.adapterId) then
    local ok, err = OS.AdapterHost.SendAccept(entry.adapterId, entry.rawRider or entry.rider, entry.id, price, 45)
    if not ok then
      return false, err or "send_failed"
    end
  end
  cancelPendingDecline(entry.id)
  entry.price = price
  entry.status = "accepted"
  entry.stage = "accepted"
  entry._acceptedAt = OS.Now()
  entry.qrExpiresAt = nil
  sendQueuePositions()
  local invited = false
  if wasPending
    and not suppressRefresh
    and not OS.InCombat()
    and not OS.IsRestricted()
    and (lookupByKey(Driver.rosterKeys, entry.key) or (canInviteGroup(false) and Driver.ComputeSeats() > 0))
  then
    invited = Driver.OnInviteClicked(entry.id)
  end
  if not invited and not suppressRefresh then
    broadcastShiftIfChanged()
    emitChanged()
  end
  return true
end

function Driver.Decline(reqId, reason)
  local entry, idx = findEntryById(reqId)
  if not entry then
    return false
  end
  if isBillable(entry) then
    recordRideStats(entry)
  end
  sendDeclineWithRetry(entry.adapterId, entry.rawRider or entry.rider, entry.id, reason or "busy", false)
  completeOrDropEntry(entry, idx)
  return true
end

;(function()
  local function sendUnionAcceptOnce(entry, target)
    if entry.adapterId == "sumunion"
      and not entry._suOkSent
      and OS.AdapterHost.SendAccept(entry.adapterId, target, entry.id, entry.price, 45)
    then
      entry._suOkSent = true
    end
  end

  function Driver.OnInviteClicked(reqId, isAuto)
    local entry = resolveTargetOrFirst(reqId)
    if not entry then
      return false, "no_entry"
    end
    if OS.IsRestricted() then
      return false, "restricted"
    end
    if rejectIfNotRestingMage(entry) then
      return false, "not_resting"
    end
    local inGroup = lookupByKey(Driver.rosterKeys, entry.key) ~= nil
    if not inGroup then
      if not canInviteGroup(false) then
        OS.Print("Only the party/raid leader or assistant can invite riders.")
        return false, "not_leader"
      end
      if (Driver.ComputeSeats() + (lookupByKey(Driver.pendingInvites, entry.key) and 1 or 0)) <= 0 then
        OS.Print("No open group seats available.")
        return false, "full"
      end
    end
    local acceptedNow = false
    if entry.status == "pending" then
      local ok, err = Driver.AcceptById(entry.id, true)
      if not ok then
        return false, err
      end
      acceptedNow = true
    end
    entry.qrExpiresAt = nil
    local target = entry.rawRider or entry.rider
    if inGroup then
      clearPendingInvite(entry.key)
      entry.stage = "joined"
      sendUnionAcceptOnce(entry, target)
      sendEntryStage(entry, "ingroup")
      return syncShiftAfterToggle()
    end
    if not inviteUnitRaw(target) then
      if acceptedNow then
        broadcastShiftIfChanged()
        emitChanged()
      end
      return false, "invite_failed"
    end
    local now = OS.Now()
    if entry.isQuickRide then
      recentAutoInviteAt[entry.key] = now
      pruneTimestampMap(recentAutoInviteAt, 60, now)
    end
    Driver.pendingInvites[entry.key] = now + 60
    entry.stage = "invited"
    lastInvitedKey = entry.key
    sendUnionAcceptOnce(entry, target)
    sendEntryStage(entry, "invited")
    -- Optional invite whisper runs strictly on user click outside combat/restrictions.
    local cfg = driverCfg()
    local invOn = not OS.IsSecret(cfg.inviteWhisperEnabled) and cfg.inviteWhisperEnabled == true
    if not isAuto and invOn and not OS.InCombat() and not OS.IsRestricted() and not entry._invWhisSent then
      local tpl = cfg.inviteText
      tpl = (not OS.IsSecret(tpl) and isString(tpl)) and OS.Sanitize(tpl, 180) or ""
      if tpl ~= "" then
        local msg = OS.FormatTemplate(tpl, {
          rider = entry.rider,
          dest = OS.Sanitize(driverCfg().dest, 40),
          price = freeLabel(entry) and OS.FormatMoney(entry.price, "Free") or OS.FormatMoney(entry.price),
          driver = OS.PlayerName(),
        }, 200)
        if msg ~= "" then
          if OS.IsTestMode() then
            OS.Print("[Test Mode] Invite whisper -> " .. OS.CleanName(entry.rider) .. ": " .. msg)
            entry._invWhisSent = true
          else
            local chat = OS.AdapterHost and OS.AdapterHost.Get("chat")
            if chat and isFunc(chat.SendWhisperSafe) and chat.SendWhisperSafe(target, msg) then
              entry._invWhisSent = true
            end
          end
        end
      end
    end
    return syncShiftAfterToggle()
  end
end)()

function Driver.KickRider(reqId)
  local entry = resolveTargetOrFirst(reqId)
  if not entry then
    return false, "no_entry"
  end
  if OS.IsRestricted() then
    return false, "restricted"
  end
  if not OS.IsTestMode() and not canInviteGroup(true) then
    OS.Print("Only the party/raid leader or assistant can remove riders.")
    return false, "not_leader"
  end
  local rawTarget = entry.rawRider or entry.rider
  local compact = OS.CompactTarget(rawTarget)
  local ok = false
  if OS.IsTestMode() then
    OS.Print("[Test Mode] Simulated kick for " .. OS.CleanName(rawTarget) .. ".")
    ok = true
  else
    local kickFn = uninviteUnitFn()
    if kickFn then
      ok = pcall(kickFn, compact)
    end
  end
  if not ok then
    return false, "kick_failed"
  end
  recentAutoInviteAt[entry.key] = OS.Now()
  Driver.Decline(entry.id, "kicked")
  return true
end

function Driver.OpenTradeWith(reqId)
  local entry = resolveTargetOrFirst(reqId)
  if not entry then
    return false, "no_entry"
  end
  if OS.InCombat() or OS.IsRestricted() then
    OS.Print("Cannot open trade during combat.")
    return false, "combat"
  end
  if OS.IsTestMode() then
    if OS.TestMode and isFunc(OS.TestMode.SimulateTrade) then
      return OS.TestMode.SimulateTrade(entry.id)
    end
    OS.Print("[Test Mode] Simulated trade with " .. OS.CleanName(entry.rider) .. ".")
    return true
  end
  local unit = Driver.FindUnitToken(entry.rawRider or entry.rider)
  if not unit then
    OS.Print(entry.rider .. " is not in your party or raid.")
    return false, "not_in_group"
  end
  if isFunc(CheckInteractDistance) and not safeBool(CheckInteractDistance, unit, 2) then
    OS.Print(entry.rider .. " is too far away to trade.")
    return false, "out_of_range"
  end
  if not isFunc(InitiateTrade) then
    return false, "unavailable"
  end
  if isFunc(OS.ClearAutoTradeGuard) then
    OS.ClearAutoTradeGuard()
  end
  -- Opens the trade window only; gold verification and confirmation remain manual.
  if not pcall(InitiateTrade, unit) then
    return false, "trade_failed"
  end
  return true
end

function Driver.PumpAutoTrade()
  if OS.IsTestMode()
    or Driver.state == "closed"
    or driverCfg().autoTrade == false
    or (isFunc(OS.IsAutoTradeBlocked) and OS.IsAutoTradeBlocked())
    or OS.InCombat()
    or OS.IsRestricted()
    or OS.PlayerIsDead()
    or OS.PlayerOnTaxi()
  then
    return false
  end
  local now = OS.Now()
  local tradeState = Driver.tradeState
  if tradeState and (
    tradeState.open
    or (tradeState.closedAt > 0 and now >= tradeState.closedAt and (now - tradeState.closedAt) < 3)
  ) then
    return false
  end
  local asked = Driver._atAsked
  if asked and not asked.came and now >= asked.at and (now - asked.at) < 2 then
    return false
  end
  for idx = 1, #Driver.queue do
    local entry = Driver.queue[idx]
    if entry and entry.stage == "arrived" and not entry.paid and not entry._atOpened and clampFloor(entry.price, 0) > 0 then
      if not entry._arrivedAt or now < entry._arrivedAt then
        entry._arrivedAt = now
      end
      if now >= entry._arrivedAt
        and (now - entry._arrivedAt) >= 1
        and (entry._atTries or 0) < 3
        and (not entry._atAt or now < entry._atAt or (now - entry._atAt) >= 2.5)
      then
        local unit = resolveUnitToken(entry)
        if unit then
          local ok, err = false, "unavailable"
          if isFunc(OS.SafeInitiateTrade) then
            ok, err = OS.SafeInitiateTrade(unit, true)
          end
          if ok then
            entry._atTries = (entry._atTries or 0) + 1
            entry._atAt = now
            Driver._atAsked = {
              id = entry.id,
              key = entry.key,
              at = now,
              came = false,
            }
            return true
          elseif err == "blocked" then
            return false
          end
        end
      end
    end
  end
  return false
end

local function confirmSummonCast(entry, stage)
  if not entry then
    return false, "no_entry"
  end
  stage = stage or "summoning"
  local ok, err = sendEntryStage(entry, stage)
  if not ok then
    return false, err or "send_failed"
  end
  entry.stage = stage
  Driver.castingReqId = entry.id
  Driver.pendingSummonAt = 0
  Driver.pendingSummonReqId = nil
  evaluateAutoPause()
  emitChanged()
  return true
end

function Driver.OnSummonClicked(reqId)
  local entry = resolveTargetOrFirst(reqId)
  if not entry then
    return false, "no_entry"
  end
  if OS.IsRestricted() then
    return false, "restricted"
  end
  if Driver.castingReqId == entry.id then
    return true, "casting"
  end
  local now = OS.Now()
  if Driver.lastSummonFailAt > 0 and now >= Driver.lastSummonFailAt and (now - Driver.lastSummonFailAt) <= 0.25 then
    Driver.lastSummonFailAt = 0
    return false, "cast_failed"
  end
  if Driver.lastSummonCastAt > 0 and (now - Driver.lastSummonCastAt) <= 1 then
    local stage = Driver.lastSummonCastStage or "summoning"
    Driver.lastSummonCastAt = 0
    Driver.lastSummonCastStage = nil
    return confirmSummonCast(entry, stage)
  end
  Driver.pendingSummonReqId = entry.id
  Driver.pendingSummonAt = now
  emitChanged()
  return true, "pending_cast"
end

function Driver.MarkPaid(reqId)
  local entry = resolveTargetOrFirst(reqId)
  if not entry then
    return false, "no_entry"
  end
  entry.paid = true
  entry.stage = "paid"
  sendEntryStage(entry, "paid")
  evaluateAutoPause()
  emitChanged()
  return true
end

function Driver.MarkDone(reqId)
  local entry, idx = findEntryById(reqId)
  if not entry then
    return false
  end
  if supportsQueueProtocol(entry.adapterId) then
    OS.AdapterHost.SendStage(entry.adapterId, entry.rawRider or entry.rider, entry.id, "done")
  end
  if isBillable(entry) or entry.stage == "summon_accepted" then
    recordRideStats(entry)
  end
  completeOrDropEntry(entry, idx, OS.Now())
  return true
end

function Driver.DismissCompleted(kind, reqId)
  if clearCompletedSlots(kind, reqId) == 0 then
    return false
  end
  emitChanged()
  return true
end

function Driver.ClearLog(kind)
  if OS.IsSecret(kind) then
    return 0
  end
  local cleared, lane = clearCompletedSlots(kind)
  local queueModified = false
  for idx = #Driver.queue, 1, -1 do
    local entry = Driver.queue[idx]
    if (not lane or (lane == "mss") == (entry.isMageScroll == true))
      and not lookupByKey(Driver.rosterKeys, entry.key)
      and entry.stage ~= "arrived"
      and not isBillable(entry)
    then
      declineAndRemove(entry, idx, "busy")
      cleared = cleared + 1
      queueModified = true
    end
  end
  if queueModified then
    sendQueuePositions()
    evaluateAutoPause()
    broadcastShiftIfChanged()
  end
  if cleared > 0 then
    emitChanged()
  end
  return cleared
end

;(function()
  local function printTestThanks(target, text)
    OS.Print("[Test Mode] Simulated thank-you whisper to " .. OS.CleanName(target) .. ": " .. text)
  end

  local function pickRaw(r)
    local v = r.rawRider
    return (OS.IsSecret(v) or v == nil) and r.rider or v
  end

  local function findCompletedById(reqId)
    local isSec = OS.IsSecret
    local function match(r)
      return not isSec(r) and type(r) == "table" and not isSec(r.id) and r.id == reqId
    end
    local r = Driver.lastCompletedSum
    if match(r) then return r end
    r = Driver.lastCompletedMss
    if match(r) then return r end
    r = Driver.lastCompleted
    if match(r) then return r end
  end

  function Driver.OnThanksClicked(reqId)
    if not OS.IsTestMode() and (OS.InCombat() or OS.IsRestricted()) then
      return false, "restricted"
    end
    if OS.IsSecret(reqId) then
      return false, "invalid"
    end
    local entry = resolveTargetOrFirst(reqId)
    if not entry then
      local rec = reqId ~= nil and findCompletedById(reqId) or nil
      if not rec then
        return false, "no_entry"
      end
      if not OS.IsSecret(rec.thanked) and rec.thanked ~= true and OS.IsTestMode() then
        printTestThanks(pickRaw(rec), Driver.BuildThanksText(rec, 200))
      end
      rec.thanked = true
      rec.thanksUntil = nil
      emitChanged()
      return true
    end
    if OS.IsTestMode() then
      printTestThanks(pickRaw(entry), Driver.BuildThanksText(entry, 200))
    end
    entry.thanked = true
    return Driver.MarkDone(entry.id)
  end

  function Driver.ThankCompleted(reqId, kind)
    if not OS.IsTestMode() and (OS.InCombat() or OS.IsRestricted()) then
      return false, "restricted"
    end
    if OS.IsSecret(reqId) or OS.IsSecret(kind) then
      return false, "invalid"
    end
    local lastSum = Driver.lastCompletedSum
    local lastMss = Driver.lastCompletedMss
    local lastAny = Driver.lastCompleted
    local lane = (kind == "sum" or kind == "mss") and kind or nil
    local rec
    if reqId ~= nil then
      rec = findCompletedById(reqId)
    else
      rec = lane == "sum" and lastSum
        or (lane == "mss" and lastMss or (lastAny or lastSum or lastMss))
    end
    if OS.IsSecret(rec) or type(rec) ~= "table" then
      return false, "no_entry"
    end
    if OS.IsSecret(rec.thanked) or rec.thanked == true then
      return false, "already_thanked"
    end
    local raw = pickRaw(rec)
    local target = (not OS.IsSecret(raw) and isString(raw)) and OS.CompactTarget(raw) or ""
    if target == "" then
      return false, "invalid"
    end
    local text = Driver.BuildThanksText(rec, 200)
    if text == "" then
      return false, "empty"
    end
    if OS.IsTestMode() then
      printTestThanks(raw, text)
      rec.thanked = true
      rec.thanksUntil = nil
      emitChanged()
      return true, "test_mode"
    end
    local chat = OS.AdapterHost and OS.AdapterHost.Get("chat")
    if not (chat and isFunc(chat.SendWhisperSafe)) then
      return false, "no_adapter"
    end
    local ok, err = chat.SendWhisperSafe(target, text)
    if ok == true then
      rec.thanked = true
      rec.thanksUntil = nil
      emitChanged()
      return true
    end
    return false, err or "send_failed"
  end
end)()

-- ==== Reachability & Next Button Planner ====

;(function()
  local EMPTY_REACH = { enabled = false }

  local function readReachFacts(adapterId)
    local adapter = OS.AdapterHost.Get(adapterId)
    return (adapter and isFunc(adapter.ReachFacts)) and adapter.ReachFacts() or EMPTY_REACH
  end

  local function formatJoinHint(facts, label, fallbackChannel, warnOrBad)
    if facts.needsManualJoin then
      return warnOrBad, "Not on " .. label, "Type /join " .. OS.Str(facts.channel, fallbackChannel)
    end
    return "check", "Joining " .. label .. "...", "Joining " .. OS.Str(facts.channel, fallbackChannel)
  end

  function Driver.ReachabilityStatus()
    if OS.IsTestMode() then
      return { level = "ok", summary = "Test Mode" }
    end
    local now = OS.Now()
    local cfg = driverCfg()
    local warlockOpen = canWarlock(cfg)
    local mssLabel = "MageSS (Mage Scroll Service)."
    local restHint = "Rest in a city or inn for " .. mssLabel

    local wuber = warlockOpen and readReachFacts("wuber") or EMPTY_REACH
    local wyft = warlockOpen and readReachFacts("wyft") or EMPTY_REACH
    local native = readReachFacts("native")
    local union = warlockOpen and readReachFacts("sumunion") or EMPTY_REACH

    local function anyEnabledFlag(field)
      return (wuber.enabled and wuber[field])
        or (wyft.enabled and wyft[field])
        or (native.enabled and native[field])
        or (union.enabled and union[field])
    end

    local function maxEnabledNum(field)
      return math.max(
        wuber.enabled and OS.Num(wuber[field], 0) or 0,
        wyft.enabled and OS.Num(wyft[field], 0) or 0,
        native.enabled and OS.Num(native[field], 0) or 0,
        union.enabled and OS.Num(union[field], 0) or 0
      )
    end

    local price = math.floor(OS.Num(cfg.price, 0))
    local seats = Driver.ComputeSeats()
    local wuberPriceOk = (not wuber.enabled) or (price == 0 and cfg.acceptQuickRides == true) or (price >= 10000)
    local isAlliance = OS.PlayerFaction() == "A"
    local ownEcho = maxEnabledNum("lastOwnEchoAt")
    local otherHeard = maxEnabledNum("lastOtherHeardAt")
    local ownAge = ownEcho > 0 and (now - ownEcho) or nil
    local otherAge = otherHeard > 0 and (now - otherHeard) or nil
    local askAge = Driver.lastRiderAskAt > 0 and (now - Driver.lastRiderAskAt) or nil
    local hasAnyChannel = (native.enabled and native.joined)
      or (wuber.enabled and wuber.joined and wuber.locked)
      or (wyft.enabled and wyft.joined and wyft.locked)
      or (union.enabled and union.joined)
    local warnOrBad = hasAnyChannel and "warn" or "bad"

    local level, summary, fixText
    if Driver.state ~= "open" then
      local isPaused = Driver.state == "paused"
      if isPaused and not warlockOpen and Driver.pauseReason == "not_resting" then
        level, summary, fixText = "warn", "Not resting", restHint
      else
        level = isPaused and "warn" or "bad"
        summary = isPaused and "Paused" or "Unavailable"
        fixText = isPaused
          and ("Paused" .. (Driver.pauseReason and (" (" .. Driver.pauseReason .. ")") or "") .. ". Click Resume when ready.")
          or "Click Start Summon Service in Drive."
      end
    elseif not warlockOpen and not OS.PlayerIsResting() then
      level, summary, fixText = "warn", "Not resting", restHint
    elseif not wuber.enabled and not wyft.enabled and not native.enabled and not union.enabled then
      level, summary = "bad", "No networks"
      fixText = warlockOpen and "Enable Wuber, Wyft, OPENSUM, or Union." or ("Enable OPENSUM for " .. mssLabel)
    elseif anyEnabledFlag("channelCapHit") then
      level, summary, fixText = "bad", "Channels full", "Leave an unused channel (/leave <name>)."
    elseif seats <= 0 then
      level, summary, fixText = "bad", "Group full", "Free a seat or change Seats Mode in Settings."
    elseif (isInGroup() or isInRaid()) and not canInviteGroup(false) then
      level, summary, fixText = "warn", "Not leader", "Ask party leader for lead or assist."
    elseif wuber.enabled and not wuber.wuberConflict and not wuberPriceOk then
      level, summary, fixText = "bad", "Price < 1g", "Raise price to 1g+ for Wuber visibility."
    elseif anyEnabledFlag("loginDeferred") then
      level, summary, fixText = "check", "Joining...", "Waiting for default chat channels."
    elseif wuber.enabled and wuber.wuberConflict then
      level, summary, fixText = warnOrBad, "Wuber conflict", "Disable Wuber addon in AddOns and /reload."
    elseif wuber.enabled and (wuber.needsManualJoin or not wuber.joined) then
      level, summary, fixText = formatJoinHint(wuber, "Wuber", isAlliance and "WuberRideA" or "WuberRideH", warnOrBad)
    elseif wyft.enabled and wyft.wyftConflict then
      level, summary, fixText = warnOrBad, "Wyft conflict", "Disable Wyft addon in AddOns and /reload."
    elseif wyft.enabled and (wyft.needsManualJoin or not wyft.joined) then
      level, summary, fixText = formatJoinHint(wyft, "Wyft", isAlliance and "WyftRideA" or "WyftRideH", warnOrBad)
    elseif native.enabled and not native.joined then
      level, summary = warnOrBad, "Not on channel"
      fixText = "Type /join " .. OS.Str(native.channel, isAlliance and "OpenSummonA" or "OpenSummonH")
    elseif union.enabled and union.tsuConflict then
      level, summary, fixText = "warn", "TSU active", "Disable TSU summons (/su summons off) or turn off Union."
    elseif union.enabled and not union.joined then
      level = (hasAnyChannel or union.tsuLoaded) and "warn" or "bad"
      summary = "Not on Union"
      fixText = "Type /join " .. OS.Str(union.channel ~= "" and union.channel or nil, "SummonersUnion")
    elseif (ownAge and ownAge <= 600) and ((otherAge and otherAge <= 300) or (askAge and askAge <= 900)) then
      level, summary = "ok", "Visible"
    else
      level, summary, fixText = "check", "Checking", "Waiting for channel echo & peer proof. Click Check again."
    end
    return { level = level, summary = summary, fixText = fixText }
  end
end)()

function Driver.CheckReachabilityNow()
  if Driver.IsBroadcasting() then
    broadcastShiftFull()
  end
  OS.AdapterHost.PingAll(true)
  emitChanged()
  return Driver.ReachabilityStatus()
end

;(function()
  local NOT_RESTING_ENTER = "Not resting — enter a City or Inn"
  local NOT_RESTING_RETURN = "Not resting — return to Inn/City"
  local SUMMON_SUB = "Click: dismounts, targets & casts Ritual of Summoning"
  local WAIT_ACCEPT_SUB = "Waiting for rider to accept summon"
  local NOT_LEADER_TITLE = "Paused - Not Party Leader"
  local NOT_LEADER_SUB = "Become party leader or leave group"
  local ENTER_INN_SUB = "Enter a City or Inn"

  local function makePlan(mode, title, sub, macro, reqId, isQuickRide, isMageScroll, isTip, tipAmount)
    return {
      mode = mode,
      title = title,
      sub = sub,
      macro = macro or "",
      reqId = reqId,
      isQuickRide = isQuickRide,
      isMageScroll = isMageScroll,
      isTip = isTip,
      tipAmount = tipAmount,
    }
  end

  local function emptyMacro()
    return ""
  end

  local function matchesLane(entry, lane)
    return not lane or (lane == "mss") == (entry.isMageScroll == true)
  end

  -- Builds a <= 255-byte secure button macro body for hardware-click thanks and optional kick.
  local function buildThanksMacro(entry, cfg, isTest, earlyLeft)
    if isTest then
      return ""
    end
    local raw = entry.rawRider
    if OS.IsSecret(raw) or raw == nil then
      raw = entry.rider
    end
    local target = (not OS.IsSecret(raw) and type(raw) == "string") and OS.CompactTarget(raw, true) or ""
    if target == "" then
      return ""
    end
    local prefix = "/stopmacro [combat]\n"
    local kickLine = ""
    if not earlyLeft
      and cfg.autoKickAfterThanks ~= false
      and (isInGroup() or isInRaid())
      and canInviteGroup(true)
      and Driver.FindUnitToken(raw)
    then
      kickLine = "/uninvite " .. target
      if (#prefix + #kickLine) > 255 then
        kickLine = ""
      end
    end
    local whisperPrefix = "/w " .. target .. " "
    local maxMsgBytes = 255 - #prefix - (kickLine ~= "" and (#kickLine + 1) or 0) - #whisperPrefix
    local msg = maxMsgBytes > 0 and Driver.BuildThanksText(entry, maxMsgBytes) or ""
    if msg ~= "" and kickLine ~= "" then
      return prefix .. whisperPrefix .. msg .. "\n" .. kickLine
    end
    if msg ~= "" then
      return prefix .. whisperPrefix .. msg
    end
    return kickLine ~= "" and (prefix .. kickLine) or ""
  end

  local function earlyRemaining(r, now)
    local isSec = OS.IsSecret
    if isSec(r) or type(r) ~= "table" or isSec(r.thanked) or r.thanked == true then
      return nil
    end
    local u = r.thanksUntil
    if not isSec(u) and type(u) == "number" and now < u then
      return math.max(1, math.ceil(u - now))
    end
  end

  local function getEarlyLeaveThanks(lane, now)
    local r = Driver[lane == "sum" and "lastCompletedSum" or (lane == "mss" and "lastCompletedMss" or "lastCompleted")]
    local left = earlyRemaining(r, now)
    if left then
      return r, left
    end
  end

  local function makeThanksPlan(entry, title, sub, isMssFlag, cfg, isTest, earlyLeft)
    local info = Driver.TipInfo(entry)
    if info.isTip then
      local tipText = OS.FormatMoney(info.tip, "0c")
      return makePlan(
        "thanks",
        "Thank Tip: " .. OS.TruncUtf8(entry.rider, 14) .. " (+" .. tipText .. ")",
        "Tip +" .. tipText .. " · " .. (earlyLeft and ("Left group · Click: whispers tip thanks (" .. earlyLeft .. "s)") or "Click: whispers tip thanks & finishes"),
        buildThanksMacro(entry, cfg, isTest, earlyLeft),
        entry.id,
        nil,
        entry.isMageScroll == true,
        true,
        info.tip
      )
    end
    return makePlan("thanks", title, sub, buildThanksMacro(entry, cfg, isTest, earlyLeft), entry.id, nil, isMssFlag, false, info.tip)
  end

  local function makeQuickRidePlan(entry)
    local countdown = entry.qrExpiresAt and (" (" .. math.max(1, -math.floor(OS.Now() - entry.qrExpiresAt)) .. "s)") or ""
    return makePlan(
      "invite",
      "Accept Quick Ride: " .. OS.TruncUtf8(entry.rider, 16) .. countdown,
      "Quick Ride · " .. OS.FormatMoney(entry.price, "Free") .. " · Click to auto-invite",
      "",
      entry.id,
      true
    )
  end

  local function makeMageWaitPlan(entry)
    return makePlan(
      "wait",
      "Waiting for " .. OS.TruncUtf8(entry.rider, 15) .. " (MageSS)",
      OS.PlayerIsResting() and "Mage will use Scroll of Liminal Passage to teleport here" or NOT_RESTING_RETURN,
      "",
      entry.id,
      nil,
      true
    )
  end

  local function pickQueueCandidates(focusReqId, lane)
    local paidEntry, summonReady, summonFallback, summoningEntry, portalEntry, arrivedEntry
    local quickRideEntry, invitedWarlock, queuedEntry, joinedMage, invitedMage, summonAccepted, notRestingMage

    local function consider(entry)
      if not matchesLane(entry, lane) then
        return
      end
      if not lane and Driver._IsBgFree(entry) and entry.stage ~= "paid" and focusReqId ~= entry.id then
        return
      end
      local stage = OS.Str(entry.stage, entry.status)
      local rosterInfo = lookupByKey(Driver.rosterKeys, entry.key)
      if stage == "paid" and not paidEntry then
        paidEntry = entry
      elseif stage == "joined" or (rosterInfo and entry.status == "accepted" and (stage == "invited" or stage == "accepted")) then
        if entry.isMageScroll then
          if not joinedMage then
            joinedMage = entry
          end
        elseif (not rosterInfo) or (rosterInfo.online ~= false and not safeBool(UnitIsDeadOrGhost, rosterInfo.unit)) then
          if not summonReady then
            summonReady = entry
          end
        elseif not summonFallback then
          summonFallback = entry
        end
      elseif stage == "summoning" and not summoningEntry then
        summoningEntry = entry
      elseif stage == "portal" and not portalEntry then
        portalEntry = entry
      elseif stage == "summon_accepted" then
        if entry.adapterId == "whisper" then
          if not portalEntry then
            portalEntry = entry
          end
        elseif not summonAccepted then
          summonAccepted = entry
        end
      elseif stage == "arrived" and not arrivedEntry then
        arrivedEntry = entry
      elseif entry.isQuickRide and stage == "queued" and entry.qrExpiresAt ~= nil and not quickRideEntry then
        quickRideEntry = entry
      elseif stage == "invited" then
        if entry.isMageScroll then
          if not invitedMage then
            invitedMage = entry
          end
        elseif not invitedWarlock then
          invitedWarlock = entry
        end
      elseif stage == "queued" or stage == "accepted" or entry.status == "pending" then
        if entry.isMageScroll and not OS.PlayerIsResting() then
          if not notRestingMage then
            notRestingMage = entry
          end
        elseif not queuedEntry then
          queuedEntry = entry
        end
      end
    end

    if focusReqId then
      local focused = findEntryById(focusReqId)
      if focused then
        consider(focused)
      end
    end
    local queue = Driver.queue
    for idx = 1, #queue do
      consider(queue[idx])
    end
    return paidEntry, summonReady, summonFallback, summoningEntry, portalEntry, arrivedEntry,
      quickRideEntry, invitedWarlock, queuedEntry, joinedMage, invitedMage, summonAccepted, notRestingMage
  end

  local function planIdleState(cfg, lane)
    if Driver.state == "paused" then
      local isMss = (lane == "mss") or (not lane and not canWarlock(cfg) and isMageScrollEnabled(cfg))
      if isMss and not Driver.manualPause and Driver.pauseReason == "not_leader" then
        return makePlan("idle", NOT_LEADER_TITLE, NOT_LEADER_SUB, "", nil, nil, true)
      end
      if lane == "mss" and not Driver.manualPause and Driver.pauseReason == "not_resting" and isMageScrollEnabled(cfg) and not OS.PlayerIsResting() then
        return makePlan("idle", "Not resting", ENTER_INN_SUB, "", nil, nil, true)
      end
      return makePlan(
        "wait",
        "Paused" .. (Driver.pauseReason and (" (" .. Driver.pauseReason .. ")") or ""),
        "No new invites - click Resume",
        "",
        nil,
        nil,
        isMss
      )
    end
    local dest = OS.Sanitize(cfg.dest, 40)
    if dest == "" then
      dest = "Orgrimmar"
    end
    if lane == "mss" or (not lane and not canWarlock(cfg)) then
      if lane and not isMageScrollEnabled(cfg) then
        return makePlan("idle", "MageSS disabled", "Enable MageSS in Drive Setup", "", nil, nil, true)
      end
      if not canInviteGroup(false) then
        return makePlan("idle", NOT_LEADER_TITLE, NOT_LEADER_SUB, "", nil, nil, true)
      end
      if lane and not OS.PlayerIsResting() then
        return makePlan("idle", "Not resting", ENTER_INN_SUB, "", nil, nil, true)
      end
      return makePlan(
        "idle",
        lane and "Ready for MageSS" or "Available - MageSS",
        OS.PlayerIsResting()
          and (OS.FormatMoney(clampFloor(cfg.mageScrollPrice, 0), "Free") .. " to " .. dest .. " (Resting)")
          or NOT_RESTING_ENTER,
        "",
        nil,
        nil,
        true
      )
    end
    if lane and not canWarlock(cfg) then
      return makePlan("idle", "Warlock disabled", "Enable Warlock Summons in Drive Setup")
    end
    local keyword = OS.Sanitize(cfg.whisperKeyword, 20)
    if keyword == "" then
      keyword = "summon"
    end
    return makePlan(
      "idle",
      lane and "Ready for Warlock summons" or "Available - waiting for riders",
      OS.FormatMoney(clampFloor(cfg.price, 0), cfg.acceptQuickRides and "Free" or nil) .. " to " .. dest .. " - whisper word: " .. keyword
    )
  end

  function Driver.NextButtonPlan(macroFn, focusReqId, laneKind)
    if Driver.state == "closed" then
      return makePlan("idle", "Unavailable", "Start Summon Service in Drive")
    end
    if OS.InCombat() or OS.IsRestricted() then
      return makePlan(
        "wait",
        OS.InCombat() and "Paused during combat" or "Paused (restricted)",
        "Actions resume when combat ends"
      )
    end
    OS.EnsureDB()
    local cfg = driverCfg()
    local isTest = OS.IsTestMode()
    local lane = (laneKind == "sum" or laneKind == "mss") and laneKind or nil
    local getMacro = (lane ~= "mss" and not isTest and isFunc(macroFn)) and macroFn or emptyMacro

    local paidEntry, summonReady, summonFallback, summoningEntry, portalEntry, arrivedEntry,
      quickRideEntry, invitedWarlock, queuedEntry, joinedMage, invitedMage, summonAccepted, notRestingMage =
        pickQueueCandidates(focusReqId, lane)

    if paidEntry then
      return makeThanksPlan(
        paidEntry,
        "Thank " .. OS.TruncUtf8(paidEntry.rider, 20) .. " & Finish",
        "Click: whispers thanks & finishes ride",
        paidEntry.isMageScroll == true,
        cfg,
        isTest
      )
    end
    local tradeState = Driver.tradeState
    if tradeState.open and tradeState.reqId then
      local tradingEntry = findEntryById(tradeState.reqId)
      if tradingEntry and matchesLane(tradingEntry, lane) then
        return makePlan(
          "wait",
          OS.TruncUtf8(tradingEntry.rider, 18) .. " is trading",
          "Offered " .. OS.FormatMoney(tradeState.offered, "0c") .. " / " .. OS.FormatMoney(tradingEntry.price, "0c") .. " - click Trade in game window",
          "",
          tradingEntry.id,
          nil,
          tradingEntry.isMageScroll == true
        )
      end
    end
    local earlyRec, earlyLeft = getEarlyLeaveThanks(lane, OS.Now())
    if earlyRec then
      return makeThanksPlan(
        earlyRec,
        "Thank " .. OS.TruncUtf8(earlyRec.rider, 20) .. " & Finish",
        "Left group · Click: whispers thanks (" .. earlyLeft .. "s)",
        earlyRec.isMageScroll == true,
        cfg,
        isTest,
        earlyLeft
      )
    end
    if summoningEntry then
      return makePlan("wait", "Summoning " .. OS.TruncUtf8(summoningEntry.rider, 22), "Your crew clicks the portal", "", summoningEntry.id)
    end
    if summonReady then
      return makePlan("summon", "Summon: " .. OS.TruncUtf8(summonReady.rider, 22), SUMMON_SUB, getMacro(summonReady), summonReady.id)
    end
    if portalEntry then
      if portalEntry.adapterId == "whisper" then
        return makePlan(
          "summon",
          "Re-summon or wait: " .. OS.TruncUtf8(portalEntry.rider, 16),
          "Whisper rider has no addon; click Done after trade",
          getMacro(portalEntry),
          portalEntry.id
        )
      end
      return makePlan("summon", "Summon sent to " .. OS.TruncUtf8(portalEntry.rider, 20), WAIT_ACCEPT_SUB, getMacro(portalEntry), portalEntry.id)
    end
    if arrivedEntry then
      if clampFloor(arrivedEntry.price, 0) <= 0 then
        if arrivedEntry.isMageScroll then
          return makeThanksPlan(
            arrivedEntry,
            "Finish free MageSS: " .. OS.TruncUtf8(arrivedEntry.rider, 13),
            "Click to thank & finish MageSS ride",
            true,
            cfg,
            isTest
          )
        end
        return makeThanksPlan(
          arrivedEntry,
          (freeLabel(arrivedEntry) and "Finish free ride: " or "Finish ride: ") .. OS.TruncUtf8(arrivedEntry.rider, 16),
          "Click to finish ride",
          nil,
          cfg,
          isTest
        )
      end
      return makePlan(
        "trade",
        "Open Trade: " .. OS.TruncUtf8(arrivedEntry.rider, 16) .. " (" .. OS.FormatMoney(arrivedEntry.price) .. ")",
        "Click to open trade (or click Paid in row)",
        "",
        arrivedEntry.id,
        nil,
        arrivedEntry.isMageScroll == true
      )
    end
    if focusReqId and joinedMage and joinedMage.id == focusReqId then
      return makeMageWaitPlan(joinedMage)
    end
    if quickRideEntry then
      return makeQuickRidePlan(quickRideEntry)
    end
    if invitedWarlock then
      return makePlan(
        "summon",
        "Invited " .. OS.TruncUtf8(invitedWarlock.rider, 22),
        "Waiting to join group (click once joined to summon)",
        getMacro(invitedWarlock),
        invitedWarlock.id
      )
    end
    if Driver.state ~= "paused" and queuedEntry then
      if queuedEntry.isQuickRide then
        return makeQuickRidePlan(queuedEntry)
      end
      return makePlan(
        "invite",
        "Invite " .. OS.TruncUtf8(queuedEntry.rider, 20),
        "Click to invite rider into group",
        "",
        queuedEntry.id,
        false,
        queuedEntry.isMageScroll == true
      )
    end
    if summonFallback then
      return makePlan("summon", "Summon: " .. OS.TruncUtf8(summonFallback.rider, 22), SUMMON_SUB, getMacro(summonFallback), summonFallback.id)
    end
    if Driver.state ~= "paused" and notRestingMage then
      return makePlan("invite", "Invite " .. OS.TruncUtf8(notRestingMage.rider, 20), NOT_RESTING_ENTER, "", notRestingMage.id, false, true)
    end
    if summonAccepted then
      if summonAccepted.isMageScroll then
        return makePlan(
          "wait",
          "Teleporting: " .. OS.TruncUtf8(summonAccepted.rider, 18),
          "Mage used Scroll of Liminal Passage - arriving shortly",
          "",
          summonAccepted.id,
          nil,
          true
        )
      end
      return makePlan("wait", "Summon sent to " .. OS.TruncUtf8(summonAccepted.rider, 20), WAIT_ACCEPT_SUB, "", summonAccepted.id)
    end
    if joinedMage then
      return makeMageWaitPlan(joinedMage)
    end
    if invitedMage then
      return makePlan(
        "wait",
        "Invited " .. OS.TruncUtf8(invitedMage.rider, 22),
        OS.PlayerIsResting() and "Waiting for Mage to join group" or NOT_RESTING_RETURN,
        "",
        invitedMage.id,
        nil,
        true
      )
    end
    return planIdleState(cfg, lane)
  end

  function Driver.HasPendingEarlyThanks()
    local now = OS.Now()
    return earlyRemaining(Driver.lastCompleted, now) ~= nil
      or earlyRemaining(Driver.lastCompletedSum, now) ~= nil
      or earlyRemaining(Driver.lastCompletedMss, now) ~= nil
  end
end)()

function Driver.HasPendingQuickRide()
  for idx = 1, #Driver.queue do
    local entry = Driver.queue[idx]
    if entry and entry.isQuickRide and entry.stage == "queued" and entry.qrExpiresAt ~= nil then
      return true
    end
  end
  return false
end

-- ==== Inbound Requests, Whispers & Queue Bus Events ====

;(function()
  local ADAPTER_BADGES = {
    native = "[|cff38bdf8OS|r]",
    wuber = "[|cffa855f7W|r]",
    wyft = "[|cff2dd4bfWY|r]",
    sumunion = "[|cff34d399U|r]",
    whisper = "[|cff94a3b8Whisp|r]",
  }
  local WHISPER_EXCLUSIONS = { " thanks ", " thx ", " thank ", " cancel ", " how much ", " wts ", " nvm " }

  -- Upgrades an existing whisper queue entry when the same rider follows up via a structured adapter.
  -- Returns ok, declineReason (nil declineReason means do not emit a decline).
  local function tryUpgradeWhisperEntry(req, existing, fullRider, riderKey, reqDest, price, isUnion, isQuick, isMage, now, cfg)
    if isQuick or isMage or existing.stage == "arrived" or existing.stage == "paid" or OS.IsRestricted() then
      return false, "busy"
    end
    if isUnion and (
      (existing.status == "pending" and cfg.autoInvite == false)
      or (
        not lookupByKey(Driver.rosterKeys, riderKey)
        and existing.stage ~= "invited"
        and existing.stage ~= "joined"
        and existing.stage ~= "summoning"
        and existing.stage ~= "portal"
      )
    ) then
      return false, "busy"
    end
    local upgradePrice = clampFloor(cfg.price, price)
    if not OS.AdapterHost.SendAccept(req.adapterId, fullRider, req.id, upgradePrice, 45) then
      return false, nil
    end
    local oldId = existing.id
    existing.id = req.id
    existing.adapterId = req.adapterId
    existing.rawRider = fullRider
    existing.isQuickRide = false
    existing.price = upgradePrice
    if isUnion then
      existing._suOkSent = true
    end
    if reqDest ~= "" then
      existing.dest = reqDest
    end
    if Driver.pendingSummonReqId == oldId then
      Driver.pendingSummonReqId = existing.id
    end
    if Driver.castingReqId == oldId then
      Driver.castingReqId = existing.id
    end
    if Driver.tradeState.reqId == oldId then
      Driver.tradeState.reqId = existing.id
    end
    if Driver._pendTrade and Driver._pendTrade.id == oldId then
      Driver._pendTrade.id = existing.id
    end
    if existing.status == "pending" and cfg.autoInvite ~= false then
      existing.status = "accepted"
      existing.stage = "accepted"
      existing._acceptedAt = now
    end
    local stage = existing.stage
    if stage == "invited" or stage == "summoning" or stage == "portal" or stage == "paid" then
      sendEntryStage(existing, stage)
    elseif stage == "joined" then
      sendEntryStage(existing, "ingroup")
    elseif stage == "queued" or stage == "accepted" then
      sendQueuePositions()
    end
    emitChanged()
    return true, nil
  end

  local function handleQuickRideEntry(entry)
    if Driver.IsBroadcasting() then
      broadcastShiftFull()
    end
    emitChanged()
    OS.PlayAlert("request")
    OS.Print(
      "New |cfffbbf24[QUICK]|r" .. (ADAPTER_BADGES[entry.adapterId] or "")
        .. " from " .. entry.rider .. " (" .. OS.FormatMoney(entry.price, "Free") .. ") — click Accept within 5s!"
    )
    local entryId = entry.id
    OS.After(5, function()
      local rec, idx = findEntryById(entryId)
      if not rec or rec.stage ~= "queued" then
        return
      end
      rec.qrExpiresAt = nil
      table.remove(Driver.queue, idx)
      sendDeclineWithRetry(rec.adapterId, rec.rawRider or rec.rider, rec.id, "timeout", false)
      if not rec._qrRestricted and not OS.InCombat() and not OS.IsRestricted() then
        OS.EnsureDB()
        driverCfg().acceptQuickRides = false
        OS.Print("Quick Ride turned off (not accepted within 5s). Your normal shift is still open.")
      end
      Driver._PumpBgFree()
      sendQueuePositions()
      if Driver.IsBroadcasting() then
        broadcastShiftFull()
      end
      emitChanged()
    end)
    return true
  end

  local function handleRideRequest(req)
    local fullRider = OS.FullName(req.rawRider or req.rider)
    local riderKey = OS.Key(fullRider)
    if riderKey == "" or OS.IsSelf(fullRider) then
      return false
    end
    if OS.Block and OS.Block.IsBlocked(fullRider, "rider") then
      return false
    end
    local function decline(reason)
      sendDeclineWithRetry(req.adapterId, fullRider, req.id, reason, true)
      return false
    end
    if Driver.state == "closed" then
      return decline("closed")
    end
    evaluateAutoPause()
    if Driver.state == "paused" then
      return decline(Driver.pauseReason or "busy")
    end
    if findEntryById(req.id) then
      return false
    end
    OS.EnsureDB()
    local isUnion = (req.adapterId == "sumunion")
    local isMage = (req.isMageScroll == true)
    local cfg = driverCfg()
    local now = OS.Now()
    if isMage then
      if not isMageScrollEnabled(cfg) then
        return decline("no_mage_scroll")
      end
      if not canInviteGroup(false) then
        return decline("not_leader")
      end
      if not OS.PlayerIsResting() then
        return decline("not_resting")
      end
    elseif not canWarlock(cfg) then
      return decline("closed")
    end
    local driverDest = OS.Sanitize(cfg.dest or "", 40)
    local reqDest = isUnion and "" or OS.Sanitize(req.dest or "", 40)
    if not isUnion and reqDest ~= "" and not OS.Places.GoesTo(cfg.dest or "", reqDest) then
      return decline("closed")
    end
    local isQuick = (not isUnion and not isMage) and not not req.isQuickRide or false
    local price = math.min(999999999, clampFloor(isMage and cfg.mageScrollPrice or (isQuick and req.price or cfg.price), 0))

    for idx = 1, #Driver.queue do
      local existing = Driver.queue[idx]
      if keysMatch(existing.key, riderKey) then
        if existing.stage == "paid" and not lookupByKey(Driver.rosterKeys, riderKey) then
          recordRideStats(existing)
          cleanupEntry(existing)
          table.remove(Driver.queue, idx)
          break
        elseif isStructuredAdapter(req.adapterId) and existing.adapterId == "whisper" then
          local upgraded, reason = tryUpgradeWhisperEntry(req, existing, fullRider, riderKey, reqDest, price, isUnion, isQuick, isMage, now, cfg)
          if upgraded then
            return true
          end
          if reason then
            return decline(reason)
          end
          return false
        end
        return decline("busy")
      end
    end

    local recentAt = lookupByKey(recentAutoInviteAt, riderKey)
    local onCooldown = recentAt and (now - recentAt) < 60
    if isQuick then
      if not (cfg.acceptQuickRides == true and cfg.autoInvite ~= false) then
        return decline("no_quickride")
      end
      local basePrice = clampFloor(cfg.price, 0)
      local priceValid = (basePrice == 0) and (price == 0)
        or (basePrice > 0 and price >= 1000 and price <= 20000 and (price % 1000) == 0)
      if not priceValid then
        return decline("price")
      end
      local warlockQueued = 0
      for idx = 1, #Driver.queue do
        if not Driver.queue[idx].isMageScroll then
          warlockQueued = warlockQueued + 1
        end
      end
      if warlockQueued > 0
        or OS.InCombat()
        or OS.IsRestricted()
        or OS.PlayerIsAFK()
        or OS.PlayerIsDead()
        or OS.PlayerInInstance()
        or OS.PlayerOnTaxi()
        or not canInviteGroup(false)
        or Driver.ComputeSeats() <= 0
        or onCooldown
      then
        return decline("busy")
      end
    elseif #Driver.queue >= 25 then
      return decline("full")
    end

    local entry = {
      id = req.id,
      rider = OS.CleanName(fullRider),
      rawRider = fullRider,
      key = riderKey,
      adapterId = req.adapterId,
      dest = (reqDest ~= "" and reqDest or driverDest),
      price = price,
      isQuickRide = isQuick,
      isMageScroll = isMage,
      qrExpiresAt = isQuick and (now + 5) or nil,
      status = "pending",
      stage = "queued",
    }
    Driver.queue[#Driver.queue + 1] = entry
    Driver.lastRiderAskAt = now
    if isQuick then
      return handleQuickRideEntry(entry)
    end

    local isBgFree = (isMage and price <= 0 and cfg.hudLayout ~= "split")
    if not isBgFree then
      OS.PlayAlert("request")
    end
    OS.Print(
      (isMage and "New |cff38bdf8[MageSS]|r" or "New |cff38bdf8[NORM]|r")
        .. (ADAPTER_BADGES[entry.adapterId] or "")
        .. " from " .. entry.rider .. " (" .. OS.FormatMoney(entry.price, freeLabel(entry)) .. ")"
    )
    local qrReserve = Driver.HasPendingQuickRide() and 1 or 0
    local autoInvited = false
    if not onCooldown
      and (isBgFree or cfg.autoInvite ~= false)
      and not OS.InCombat()
      and not OS.IsRestricted()
      and not OS.PlayerInInstance()
      and not OS.PlayerOnTaxi()
      and not OS.PlayerIsDead()
      and (isBgFree or qrReserve == 0)
      and (lookupByKey(Driver.rosterKeys, riderKey) or (canInviteGroup(false) and Driver.ComputeSeats() > qrReserve))
    then
      recentAutoInviteAt[riderKey] = now
      pruneTimestampMap(recentAutoInviteAt, 60, now)
      autoInvited = Driver.OnInviteClicked(entry.id, true)
    end
    if not autoInvited and entry.status == "pending" then
      if supportsQueueProtocol(req.adapterId) then
        sendQueuePositions()
      end
      broadcastShiftIfChanged()
      emitChanged()
    end
    return true
  end

  OS.On("RIDE_REQUEST", function(req)
    if isTable(req) and req.id and req.rider then
      handleRideRequest(req)
    end
  end)

  OS.RegisterEvent("CHAT_MSG_WHISPER", function(_, text, sender)
    if OS.IsTestMode() or Driver.state ~= "open" or OS.IsSecret(text) or OS.IsSecret(sender) then
      return
    end
    OS.EnsureDB()
    local cfg = driverCfg()
    if not canWarlock(cfg) then
      return
    end
    local lowerUtf8 = OS.LowerUtf8
    local keyword = cfg.whisperKeyword
    local aggressive = isStrictTrue(cfg.aggressiveWhispers)
    keyword = lowerUtf8((not OS.IsSecret(keyword) and isString(keyword)) and keyword or "summon"):match("^%s*(.-)%s*$") or ""
    if keyword == "" and not aggressive then
      return
    end
    sender = OS.FullName(sender)
    if sender == "" or OS.IsSelf(sender) then
      return
    end
    local msg = lowerUtf8(OS.Str(text, ""))
    if msg:find("?", 1, true) then
      return
    end
    local norm = msg:gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    if norm == "" then
      return
    end
    local paddedNorm = " " .. norm .. " "
    local stripped = msg:gsub("[%c%p]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    local paddedStripped = stripped ~= "" and (" " .. stripped .. " ") or ""
    if paddedStripped ~= "" then
      for idx = 1, #WHISPER_EXCLUSIONS do
        if paddedStripped:find(WHISPER_EXCLUSIONS[idx], 1, true) then
          return
        end
      end
    end
    local function matchesWord(word)
      if word == "" then
        return false
      end
      if word:find("[%c%p]") then
        local collapsed = word:gsub("%s+", " ")
        return norm == collapsed or paddedNorm:find(" " .. collapsed .. " ", 1, true) ~= nil
      end
      if word:find("^%d+$") then
        return stripped == word
      end
      return paddedStripped ~= "" and paddedStripped:find(" " .. word:gsub("%s+", " ") .. " ", 1, true) ~= nil
    end
    local matched = matchesWord(keyword)
    if not matched and aggressive then
      for token in OS.Str(cfg.aggressiveWords, "sum, summ, +, +1, 1+, 1, inv"):gmatch("[^,;]+") do
        local word = lowerUtf8(token:match("^%s*(.-)%s*$") or "")
        if matchesWord(word) then
          matched = true
          break
        end
      end
    end
    if not matched then
      return
    end
    handleRideRequest({
      id = OS.NewId(),
      rider = OS.CleanName(sender),
      rawRider = sender,
      adapterId = "whisper",
      dest = OS.Sanitize(cfg.dest or "Orgrimmar", 40),
      price = clampFloor(cfg.price, 0),
    })
  end)
end)()

OS.On("BLOCKLIST_CHANGED", function()
  if not OS.Block then
    return
  end
  local changed = false
  for idx = #Driver.queue, 1, -1 do
    local entry = Driver.queue[idx]
    if entry
      and entry.stage ~= "arrived"
      and entry.stage ~= "paid"
      and OS.Block.IsBlocked(entry.rawRider or entry.rider, "rider")
    then
      cleanupEntry(entry)
      table.remove(Driver.queue, idx)
      changed = true
    end
  end
  if changed then
    sendQueuePositions()
    evaluateAutoPause()
    broadcastShiftIfChanged()
    emitChanged()
  end
end)

OS.On("RIDE_EVENT", function(ev)
  if not isTable(ev) or not ev.id then
    return
  end
  local entry, idx = findEntryById(ev.id)
  if not entry then
    return
  end
  local fromKey = OS.Key(ev.from)
  if fromKey == "" or not keysMatch(fromKey, entry.key) then
    return
  end
  if ev.kind == "C" then
    local stage = entry.stage
    if stage == "arrived" or stage == "paid" then
      return
    end
    if stage == "invited" or stage == "joined" or stage == "summoning" or stage == "portal" or stage == "summon_accepted" then
      OS.Print(entry.rider .. " cancelled while " .. stage .. "!")
      OS.PlayAlert("cancel")
    end
    completeOrDropEntry(entry, idx, nil, 1)
  elseif ev.kind == "Y" then
    if entry.status == "accepted"
      and entry.stage ~= "summon_accepted"
      and entry.stage ~= "arrived"
      and entry.stage ~= "paid"
    then
      if OS.IsTestMode() or resolveUnitToken(entry) ~= nil then
        entry.stage = isStrictTrue(entry.paid) and "paid" or "summon_accepted"
        if entry.stage == "paid" then
          sendEntryStage(entry, "paid")
        end
        evaluateAutoPause()
        emitChanged()
      end
    end
  elseif ev.kind == "L" then
    if entry.status == "accepted" and entry.stage ~= "arrived" and entry.stage ~= "paid" then
      local unit = resolveUnitToken(entry)
      if OS.IsTestMode()
        or (unit ~= nil and (
          isSameMapVisible(unit)
          or entry.stage == "summoning"
          or entry.stage == "portal"
          or entry.stage == "summon_accepted"
          or entry.isMageScroll
        ))
      then
        if OS.Driver._IsBgFree(entry) then
          OS.Driver._FinishBgFree(entry)
          return
        end
        if markArrived(entry, true) then
          emitChanged()
        end
      end
    end
  end
end)

-- ==== Spellcast, Lifecycle, Status/Roster, System & Trade Events ====

;(function()
  local registerEvent = OS.RegisterEvent
  local CHANNEL_START = "UNIT_SPELLCAST_CHANNEL_START"
  local ritualSpellName

  local function getRitualSpellName()
    if ritualSpellName ~= nil then
      return ritualSpellName
    end
    local spellFn = (isTable(C_Spell) and isFunc(C_Spell.GetSpellName)) and C_Spell.GetSpellName
      or (isFunc(GetSpellInfo) and GetSpellInfo or nil)
    if spellFn then
      local ok, name = pcall(spellFn, 698)
      if ok and not OS.IsSecret(name) and isString(name) and name ~= "" then
        ritualSpellName = name:lower()
        return ritualSpellName
      end
    end
  end

  local function matchesRitualName(val)
    if not isString(val) or OS.IsSecret(val) or val == "" then
      return false
    end
    local lower = val:lower()
    local localized = getRitualSpellName()
    return (localized and lower == localized) or lower:find("ritual of summoning", 1, true) ~= nil
  end

  local function isRitualSpell(argA, argB)
    if argA == nil and argB == nil then
      return true
    end
    if not OS.IsSecret(argB) then
      if type(argB) == "number" then
        return argB == 698
      end
      if argB ~= nil and tonumber(argB) == 698 then
        return true
      end
    end
    if not OS.IsSecret(argA) then
      if type(argA) == "number" then
        return argA == 698
      end
      if argA ~= nil and tonumber(argA) == 698 then
        return true
      end
    end
    return matchesRitualName(argA) or matchesRitualName(argB)
  end

  local function revertCastStage(entry)
    local unit = Driver.FindUnitToken(entry.rawRider or entry.rider)
    entry.stage = unit and "joined" or "accepted"
    if not unit then
      entry._acceptedAt = OS.Now()
    end
  end

  local function onCastStart(event, unit, arg1, arg2)
    if OS.IsSecret(unit) or unit ~= "player" or not isRitualSpell(arg1, arg2) then
      return
    end
    Driver.lastSummonFailAt = 0
    local now = OS.Now()
    local stage = (event == CHANNEL_START) and "portal" or "summoning"
    if event == CHANNEL_START and Driver.castingReqId then
      local active = findEntryById(Driver.castingReqId)
      if active and active.stage == "summoning" then
        confirmSummonCast(active, "portal")
        return
      end
    end
    if Driver.pendingSummonReqId and (now - Driver.pendingSummonAt) <= 10 then
      local pending = findEntryById(Driver.pendingSummonReqId)
      if pending then
        confirmSummonCast(pending, stage)
        return
      end
    end
    Driver.lastSummonCastAt = now
    Driver.lastSummonCastStage = stage
  end

  local function onCastFailOrInterrupt(event, unit, arg1, arg2)
    if OS.IsSecret(unit) or unit ~= "player" or not isRitualSpell(arg1, arg2) then
      return
    end
    if event == "UNIT_SPELLCAST_FAILED" then
      Driver.lastSummonFailAt = OS.Now()
      if not Driver.castingReqId then
        Driver.lastSummonCastAt = 0
        Driver.lastSummonCastStage = nil
      end
    end
    local changed = false
    local hadOtherPending = (Driver.pendingSummonReqId ~= nil and Driver.pendingSummonReqId ~= Driver.castingReqId)
    if Driver.pendingSummonReqId then
      Driver.pendingSummonAt = 0
      Driver.pendingSummonReqId = nil
      changed = true
    end
    if event == "UNIT_SPELLCAST_INTERRUPTED" and not hadOtherPending and Driver.castingReqId then
      local active = findEntryById(Driver.castingReqId)
      Driver.castingReqId = nil
      if active and (active.stage == "summoning" or active.stage == "portal") then
        revertCastStage(active)
        sendEntryStage(active, "failed")
        OS.Print("Summon failed or interrupted for " .. active.rider .. ".")
        changed = true
      end
    end
    if changed then
      evaluateAutoPause()
      emitChanged()
    end
  end

  registerEvent("UNIT_SPELLCAST_START", onCastStart)
  registerEvent(CHANNEL_START, onCastStart)
  registerEvent("UNIT_SPELLCAST_FAILED", onCastFailOrInterrupt)
  registerEvent("UNIT_SPELLCAST_INTERRUPTED", onCastFailOrInterrupt)

  registerEvent("UNIT_SPELLCAST_CHANNEL_STOP", function(_, unit, arg1, arg2)
    if not OS.IsSecret(unit) and unit == "player" and Driver.castingReqId and isRitualSpell(arg1, arg2) then
      local active = findEntryById(Driver.castingReqId)
      Driver.castingReqId = nil
      if active and active.stage == "summoning" then
        revertCastStage(active)
        evaluateAutoPause()
        emitChanged()
      end
    end
  end)

  registerEvent("UNIT_SPELLCAST_SUCCEEDED", function(_, unit, arg1, arg2, arg3, arg4)
    if OS.IsTestMode() or #Driver.queue == 0 or OS.IsSecret(unit) or not isString(unit) then
      return
    end
    if not (unit:match("^party%d+$") or unit:match("^raid%d+$")) then
      return
    end
    local liminalSpell = OS.LIMINAL_SCROLL_SPELL or 434752
    if not (
      (not OS.IsSecret(arg2) and tonumber(arg2) == liminalSpell)
      or (not OS.IsSecret(arg1) and tonumber(arg1) == liminalSpell)
      or (not OS.IsSecret(arg3) and tonumber(arg3) == liminalSpell)
      or (not OS.IsSecret(arg4) and tonumber(arg4) == liminalSpell)
    ) then
      return
    end
    local riderKey = OS.UnitFullNameKey(unit)
    if not riderKey or riderKey == "unknown" or riderKey == OS.Key(OS.Plain(_G.UNKNOWNOBJECT)) then
      riderKey = nil
      for key, info in pairs(Driver.rosterKeys) do
        if info and info.unit == unit then
          riderKey = key
          break
        end
      end
    end
    if not riderKey or riderKey == "" then
      return
    end
    local changed = false
    for idx = #Driver.queue, 1, -1 do
      local entry = Driver.queue[idx]
      if entry and entry.isMageScroll and entry.stage == "joined" and keysMatch(entry.key, riderKey) then
        entry.stage = "summon_accepted"
        sendEntryStage(entry, "summon_accepted")
        changed = true
      end
    end
    if changed then
      emitChanged()
    end
  end)
end)()

function Driver.OnCombatExit()
  flushPendingDeclines()
  evaluateAutoPause()
  Driver._FlushBgKick()
  Driver._PumpBgFree()
  broadcastShiftIfChanged()
end

local function pauseForRestriction()
  if OS.InCombat() or OS.IsRestricted() then
    for idx = 1, #Driver.queue do
      local entry = Driver.queue[idx]
      if entry.isQuickRide and entry.qrExpiresAt then
        entry._qrRestricted = true
      end
    end
  end
  evaluateAutoPause()
  if broadcastShiftIfChanged() then
    emitChanged()
  end
end

local function removeUnreachableRider(target)
  local key = OS.Key(target)
  local changed = false
  if key == "" then
    return false
  end
  if clearPendingInvite(key) then
    changed = true
  end
  for idx = #Driver.queue, 1, -1 do
    local entry = Driver.queue[idx]
    if keysMatch(entry.key, key)
      and not lookupByKey(Driver.rosterKeys, entry.key)
      and entry.stage ~= "arrived"
      and entry.stage ~= "paid"
    then
      cleanupEntry(entry)
      table.remove(Driver.queue, idx)
      changed = true
    end
  end
  if changed then
    sendQueuePositions()
    evaluateAutoPause()
    broadcastShiftIfChanged()
    emitChanged()
  end
  return changed
end

-- Lifecycle events, bus listeners, and periodic timers.
;(function()
  local registerEvent = OS.RegisterEvent

  OS.On("DRIVER_UNREACHABLE", removeUnreachableRider)

  registerEvent("ADDON_RESTRICTION_STATE_CHANGED", function()
    if OS.IsRestricted() then
      pauseForRestriction()
    else
      Driver.OnCombatExit()
    end
  end)

  registerEvent("PLAYER_LOGOUT", function()
    Driver._bgKick = {}
    Driver._pendTrade = nil
    Driver._atAsked = nil
    clearCompletedSlots()
    if OS.IsTestMode() then
      Driver._openSince = nil
      return
    end
    Driver.FlushStatsTime()
    Driver._openSince = nil
    declineAllQueued()
    local wasOpen = Driver.IsBroadcasting()
    Driver.state = "closed"
    if wasOpen then
      local cfg = driverCfg()
      OS.AdapterHost.CloseShift({
        dest = OS.Sanitize(cfg.dest or "Orgrimmar", 40),
        price = clampFloor(cfg.price, 0),
      })
    end
    if OS.ChannelOutbox and isFunc(OS.ChannelOutbox.FlushCloseNow) then
      OS.ChannelOutbox.FlushCloseNow()
    end
  end)

  OS.On("TESTMODE_CHANGED", function()
    if not OS.IsTestMode() then
      Driver._bgKick = {}
      Driver._pendTrade = nil
      Driver._atAsked = nil
      if clearCompletedSlots() > 0 then
        emitChanged()
      end
    end
  end)

  local function expireEarlyThanks(r, now)
    local isSec = OS.IsSecret
    if r and not isSec(r) and type(r) == "table" then
      local u = r.thanksUntil
      if u ~= nil and (isSec(u) or type(u) ~= "number" or now >= u) then
        r.thanksUntil = nil
        return true
      end
    end
  end

  OS.Every(1, function()
    if Driver._bgKick and next(Driver._bgKick) then
      Driver._FlushBgKick()
    end
    local queue = Driver.queue
    local lastAny = Driver.lastCompleted
    local lastSum = Driver.lastCompletedSum
    local lastMss = Driver.lastCompletedMss
    if #queue == 0 and not lastAny and not lastSum and not lastMss then
      return
    end
    local now = OS.Now()
    local dirty = false
    local queueModified = false
    if lastAny and now >= (lastAny.completedAt or 0) + 30 then
      dirty = true
      Driver.lastCompleted = nil
    elseif expireEarlyThanks(lastAny, now) then
      dirty = true
    end
    if lastSum and now >= (lastSum.completedAt or 0) + 30 then
      dirty = true
      Driver.lastCompletedSum = nil
    elseif expireEarlyThanks(lastSum, now) then
      dirty = true
    end
    if lastMss and now >= (lastMss.completedAt or 0) + 30 then
      dirty = true
      Driver.lastCompletedMss = nil
    elseif expireEarlyThanks(lastMss, now) then
      dirty = true
    end
    if not Driver.lastCompleted then
      Driver.lastCompleted = Driver.lastCompletedSum or Driver.lastCompletedMss
    end
    if #queue > 0 then
      if not OS.IsTestMode() and checkArrivalVisibility(true) then
        dirty = true
      end
      if not OS.IsTestMode() and #queue > 0 then
        Driver.PumpAutoTrade()
      end
      local _, expiredChanged = expirePendingInvites()
      if expiredChanged then
        queueModified = true
        dirty = true
      end
      for idx = #queue, 1, -1 do
        local entry = queue[idx]
        if not entry._testMode
          and entry.stage == "accepted"
          and not lookupByKey(Driver.rosterKeys, entry.key)
          and not lookupByKey(Driver.pendingInvites, entry.key)
          and entry._acceptedAt
          and (now - entry._acceptedAt) >= 120
        then
          declineAndRemove(entry, idx, "timeout")
          queueModified = true
          dirty = true
        end
      end
      if not OS.IsTestMode() and #queue > 0 then
        Driver._PumpBgFree()
      end
    end
    if queueModified then
      sendQueuePositions()
      evaluateAutoPause()
      broadcastShiftIfChanged()
    end
    if dirty then
      emitChanged()
    end
  end)

  OS.Every(30, function()
    Driver.FlushStatsTime()
    if #Driver.queue > 0 and not OS.IsRestricted() then
      sendQueuePositions(true)
    end
  end)
end)()

-- Player status, bag shard, group roster, and external crew refresh events.
;(function()
  local registerEvent = OS.RegisterEvent

  local function onBagUpdate(event)
    if Driver.state == "closed" then
      return
    end
    local shards = OS.ShardCount()
    local prev = lastShardCount
    if prev ~= nil and shards == prev and (event ~= "BAG_UPDATE_DELAYED" or Driver.pauseReason ~= "shards") then
      return
    end
    lastShardCount = shards
    local prevState = Driver.state
    local prevReason = Driver.pauseReason
    evaluateAutoPause()
    if prev ~= shards and Driver.state == prevState and Driver.pauseReason == prevReason then
      emitChanged()
    end
  end
  registerEvent("BAG_UPDATE", onBagUpdate)
  registerEvent("BAG_UPDATE_DELAYED", onBagUpdate)

  for _, evName in ipairs({ "PLAYER_CONTROL_LOST", "PLAYER_CONTROL_GAINED" }) do
    registerEvent(evName, evaluateAutoPause)
  end
  for _, evName in ipairs({ "PLAYER_REGEN_DISABLED", "PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST" }) do
    registerEvent(evName, pauseForRestriction)
  end

  registerEvent("PLAYER_UPDATE_RESTING", function()
    pauseForRestriction()
    Driver._PumpBgFree()
    if Driver.state == "closed" and isDriveTabVisible() then
      emitChanged()
    end
  end)

  registerEvent("PLAYER_FLAGS_CHANGED", function(_, unit)
    if unit == nil or (not OS.IsSecret(unit) and unit == "player") then
      pauseForRestriction()
    end
  end)

  registerEvent("ZONE_CHANGED_NEW_AREA", function()
    coordsCacheAt = -1
    pauseForRestriction()
  end)

  registerEvent("PLAYER_ENTERING_WORLD", function()
    coordsCacheAt = -1
    invalidateCrewCache()
    if isDriverIdle() then
      rosterDirty = true
    else
      Driver.ScanRoster()
    end
    if isDriveTabVisible() then
      Driver.RequestCrewExternalRefresh()
    end
    pauseForRestriction()
  end)

  local function onRosterOrLeaderChanged()
    if isDriverIdle() then
      rosterDirty = true
      return
    end
    Driver.ScanRoster()
    evaluateAutoPause()
    local shiftSent = broadcastShiftIfChanged()
    Driver._PumpBgFree()
    if shiftSent or (Driver.state ~= "closed" and isMageScrollEnabled(driverCfg())) or (Driver.state == "closed" and isDriveTabVisible()) then
      emitChanged()
    end
  end
  registerEvent("GROUP_ROSTER_UPDATE", onRosterOrLeaderChanged)
  registerEvent("PARTY_LEADER_CHANGED", onRosterOrLeaderChanged)

  local crewDebouncePending = false
  local function onExternalCrewEvent()
    invalidateCrewCache()
    if not isDriveTabVisible() then
      return
    end
    OS.EnsureDB()
    local crew = driverCfg().crew
    if OS.IsSecret(crew) or not isTable(crew) or #crew == 0 or crewDebouncePending then
      return
    end
    crewDebouncePending = true
    OS.After(1, function()
      crewDebouncePending = false
      if isDriveTabVisible() then
        Driver.SyncCrewStatuses(true, false, true)
      end
    end)
  end
  registerEvent("FRIENDLIST_UPDATE", onExternalCrewEvent)
  registerEvent("GUILD_ROSTER_UPDATE", onExternalCrewEvent)

  local function onUnitRosterEvent(_, unit)
    if OS.IsSecret(unit) or not isString(unit) then
      return
    end
    if (unit:match("^party%d+$") or unit:match("^raid%d+$")) and (isInGroup() or isInRaid()) then
      if isDriverIdle() then
        rosterDirty = true
        return
      end
      Driver.ScanRoster()
      broadcastShiftIfChanged()
    end
  end
  registerEvent("UNIT_CONNECTION", onUnitRosterEvent)
  registerEvent("UNIT_NAME_UPDATE", onUnitRosterEvent)
end)()

-- System invite error messages (group full, wrong faction, declined, not found).
;(function()
  local patterns

  local function plainGlobal(val, fallback)
    val = OS.Plain(val)
    return (isString(val) and val ~= "") and val or fallback
  end

  local function compileSystemPattern(val, fallback)
    val = plainGlobal(val, fallback)
    return "^" .. val:gsub("%%[1-9]?%$?s", "\1"):gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"):gsub("\1", "(.+)") .. "$"
  end

  local function ensureSystemPatterns()
    if not patterns then
      patterns = {
        plainGlobal(_G.ERR_GROUP_FULL, "Your party is full."),
        compileSystemPattern(_G.ERR_ALREADY_IN_GROUP_S, "%s is already in a group."),
        compileSystemPattern(_G.ERR_DECLINE_GROUP_S, "%s declines your group invitation."),
        plainGlobal(_G.ERR_PLAYER_WRONG_FACTION, "Target is unfriendly."),
        plainGlobal(_G.ERR_WRONG_FACTION, "You cannot invite players from the opposing faction."),
      }
    end
    return patterns
  end

  local function handleGroupFullError()
    local targetKey = (lastInvitedKey and lookupByKey(Driver.pendingInvites, lastInvitedKey) ~= nil) and lastInvitedKey or nil
    lastInvitedKey = nil
    local changed = false
    if targetKey then
      cancelUnionPending(targetKey)
      clearPendingInvite(targetKey)
      changed = true
      for idx = 1, #Driver.queue do
        local entry = Driver.queue[idx]
        if keysMatch(entry.key, targetKey) and entry.stage == "invited" and not lookupByKey(Driver.rosterKeys, entry.key) then
          if entry.adapterId == "sumunion" then
            entry._suOkSent = nil
          end
          entry.stage = "accepted"
          entry._acceptedAt = OS.Now()
        end
      end
    else
      for idx = 1, #Driver.queue do
        local entry = Driver.queue[idx]
        if entry.stage == "invited" and not lookupByKey(Driver.rosterKeys, entry.key) then
          if entry.adapterId == "sumunion" and cancelUnionPending(entry.rawRider or entry.key) then
            entry._suOkSent = nil
          end
          entry.stage = "accepted"
          entry._acceptedAt = OS.Now()
          changed = true
        end
      end
      for key in pairs(Driver.pendingInvites) do
        cancelUnionPending(key)
        Driver.pendingInvites[key] = nil
        changed = true
      end
    end
    return changed
  end

  local function handleWrongFactionError()
    local targetKey = (lastInvitedKey and lookupByKey(Driver.pendingInvites, lastInvitedKey) ~= nil) and lastInvitedKey or nil
    local newestTs = -1
    if not targetKey then
      for key, ts in pairs(Driver.pendingInvites) do
        if type(ts) == "number" and ts > newestTs then
          targetKey = key
          newestTs = ts
        end
      end
    end
    lastInvitedKey = nil
    if targetKey then
      cancelUnionPending(targetKey)
      removeUnreachableRider(targetKey)
    end
  end

  -- Returns changed, handledEarly (true when Driver.Decline already refreshed state).
  local function handleInviteResponseError(alreadyInGroup, declinedName)
    local key = OS.Key(alreadyInGroup or declinedName or "")
    if key == "" then
      return false, false
    end
    local cancelledUnion = cancelUnionPending(alreadyInGroup or declinedName)
    local clearedPending = clearPendingInvite(key)
    local matchedEntry = false
    local changed = clearedPending
    for idx = #Driver.queue, 1, -1 do
      local entry = Driver.queue[idx]
      if keysMatch(entry.key, key) and entry.stage == "invited" then
        matchedEntry = true
        if declinedName then
          Driver.Decline(entry.id, "declined")
          return false, true
        end
        if cancelledUnion then
          entry._suOkSent = nil
        end
        entry.stage = "accepted"
        entry._acceptedAt = OS.Now()
        changed = true
      end
    end
    if not matchedEntry and not clearedPending and not key:find("-", 1, true) then
      local singleEntry, matchCount = nil, 0
      for idx = 1, #Driver.queue do
        local entry = Driver.queue[idx]
        if entry.stage == "invited" and entry.key and entry.key:match("^([^%-]+)%-") == key then
          singleEntry = entry
          matchCount = matchCount + 1
        end
      end
      if matchCount == 1 then
        local ambiguous = false
        for pendKey in pairs(Driver.pendingInvites) do
          if pendKey:match("^([^%-]+)%-") == key and not keysMatch(pendKey, singleEntry.key) then
            ambiguous = true
            break
          end
        end
        if not ambiguous then
          clearPendingInvite(singleEntry.key)
          local unionCancelled = cancelUnionPending(singleEntry.rawRider or singleEntry.key)
          if declinedName then
            Driver.Decline(singleEntry.id, "declined")
            return false, true
          end
          if unionCancelled then
            singleEntry._suOkSent = nil
          end
          singleEntry.stage = "accepted"
          singleEntry._acceptedAt = OS.Now()
          changed = true
        end
      end
    end
    return changed, false
  end

  OS.RegisterEvent("CHAT_MSG_SYSTEM", function(_, msg)
    if OS.IsSecret(msg) or not isString(msg) or msg == "" or (#Driver.queue == 0 and next(Driver.pendingInvites) == nil) then
      return
    end
    local pats = ensureSystemPatterns()
    local changed = false
    if msg == pats[1] then
      changed = handleGroupFullError()
    elseif msg == pats[4] or msg == pats[5] then
      handleWrongFactionError()
      return
    else
      local notFound = OS.MatchPlayerNotFound(msg)
      if notFound then
        cancelUnionPending(notFound)
        removeUnreachableRider(notFound)
        return
      end
      local alreadyInGroup = msg:match(pats[2])
      local declinedName = not alreadyInGroup and msg:match(pats[3]) or nil
      local didChange, handledEarly = handleInviteResponseError(alreadyInGroup, declinedName)
      if handledEarly then
        return
      end
      changed = didChange
    end
    if changed then
      evaluateAutoPause()
      broadcastShiftIfChanged()
      emitChanged()
    end
  end)
end)()

-- Trade window tracking, pending trade reconciliation, and payment/tip notices.
;(function()
  local registerEvent = OS.RegisterEvent

  local function readTradeMoney(fn)
    if not isFunc(fn) then
      return 0
    end
    local ok, copper = pcall(fn)
    return (ok and not OS.IsSecret(copper)) and clampFloor(copper, 0) or 0
  end

  local function plainGlobal(val, fallback)
    val = OS.Plain(val)
    return (isString(val) and val ~= "") and val or fallback
  end

  local function printTipNotice(riderName, info, suffix)
    OS.Print("|cfffbbf24Tip received from " .. riderName .. ": +" .. OS.FormatMoney(info.tip, "0c") .. suffix .. "|r")
  end

  local function tipTotalSuffix(info, locationNote)
    return " (" .. OS.FormatMoney(info.paid, "0c") .. " total) — click Thank Tip" .. (locationNote or "") .. "!"
  end

  local function resolveTradeEntry()
    local tradeState = Driver.tradeState
    if tradeState.reqId then
      return findEntryById(tradeState.reqId)
    end
    local unknownLabel = OS.Plain(_G.UNKNOWNOBJECT)
    local npcKey, npcName = OS.UnitFullNameKey("NPC")
    local recipientName = nil
    local crossRealmStar = false
    if npcName and npcName ~= "Unknown" and npcName ~= unknownLabel then
      recipientName = npcName
    elseif TradeFrameRecipientNameText and isFunc(TradeFrameRecipientNameText.GetText) then
      local ok, rawText = pcall(TradeFrameRecipientNameText.GetText, TradeFrameRecipientNameText)
      local text = ok and OS.Plain(rawText) or nil
      if isString(text) and text ~= "" and text ~= "Unknown" and text ~= unknownLabel then
        local stripped, starCount = text:gsub("%s*%(%*%)$", "")
        recipientName = stripped
        crossRealmStar = (starCount > 0)
        npcKey = nil
      end
    end
    if not recipientName then
      return nil
    end
    local targetKey = npcKey or OS.Key(recipientName)
    local cleanLower = OS.LowerUtf8(OS.CleanName(recipientName))
    local matched = nil
    if crossRealmStar then
      local anyMatch, anyCount = nil, 0
      local prefMatch, prefCount = nil, 0
      for idx = 1, #Driver.queue do
        local entry = Driver.queue[idx]
        local riderShort = OS.LowerUtf8(entry.rider:match("^([^%-]+)%-") or "")
        local keyShort = entry.key:match("^(.-)%-[^%-]+$")
        if (riderShort ~= "" and riderShort == cleanLower) or keyShort == cleanLower then
          anyMatch = entry
          anyCount = anyCount + 1
          if lookupByKey(Driver.rosterKeys, entry.key) or entry.stage == "arrived" then
            prefMatch = entry
            prefCount = prefCount + 1
          end
        end
      end
      if anyCount == 1 then
        matched = anyMatch
      elseif prefCount == 1 then
        matched = prefMatch
      end
    else
      for idx = 1, #Driver.queue do
        local entry = Driver.queue[idx]
        if keysMatch(entry.key, targetKey) then
          matched = entry
          break
        end
      end
    end
    local openPrefix = "Trade opened with "
    local verifySuffix = " manually before clicking Trade."
    if matched then
      if Driver._pendTrade and Driver._pendTrade.id == matched.id then
        Driver._pendTrade = nil
      end
      tradeState.reqId = matched.id
      matched._atOpened = true
      if Driver._atAsked then
        if Driver._atAsked.id == matched.id then
          Driver._atAsked.came = true
        elseif Driver._atAsked.came then
          Driver._atAsked.came = false
        end
      end
      local stage = matched.stage
      if stage == "portal"
        or stage == "summon_accepted"
        or (stage == "summoning" and Driver.castingReqId ~= matched.id)
        or (matched.isMageScroll and stage == "joined")
      then
        markArrived(matched)
        if not tradeState.reqId then
          return nil
        end
      end
      if not tradeState.printed then
        tradeState.printed = true
        OS.Print(openPrefix .. matched.rider .. ". Verify " .. OS.FormatMoney(matched.price, freeLabel(matched)) .. verifySuffix)
      end
      return matched
    elseif not tradeState.printed and #Driver.queue > 0 then
      tradeState.printed = true
      local cfg = driverCfg()
      OS.Print(
        openPrefix .. OS.CleanName(recipientName) .. ". Verify "
          .. OS.FormatMoney(cfg.price or 0, cfg.acceptQuickRides and "Free" or nil)
          .. verifySuffix
      )
    end
  end

  local function onTradeMoneyUpdate()
    local tradeState = Driver.tradeState
    if not tradeState.open then
      return
    end
    if not tradeState.reqId then
      resolveTradeEntry()
    end
    tradeState.offered = math.max(0, readTradeMoney(GetTargetTradeMoney) - readTradeMoney(GetPlayerTradeMoney))
    if tradeState.reqId then
      emitChanged()
    end
  end

  local function retryResolveOpenTrade()
    if Driver.tradeState.open and not Driver.tradeState.reqId and resolveTradeEntry() then
      emitChanged()
    end
  end

  local function applyTradeCompletion(entry, activeEntry, addedCopper)
    local price = clampFloor(entry.price, 0)
    local stage = OS.Str(entry.stage, entry.status)
    local wasPaid = isStrictTrue(entry.paid)
    local totalPaid = math.min(
      2147483647,
      entry.paidAmount ~= nil and clampFloor(entry.paidAmount, 0) or (wasPaid and price or 0)
    ) + addedCopper
    if addedCopper > 0 then
      entry.paidAmount = totalPaid
    end
    local info = Driver.TipInfo(entry)
    local riderName = OS.Str(entry.rider, "")
    local isPreSummon = (stage == "joined" or stage == "summoning" or stage == "invited" or stage == "accepted")
    local isPostSummon = (stage == "portal" or stage == "summon_accepted" or stage == "arrived" or stage == "paid")
    if not activeEntry then
      if addedCopper > 0 and (price == 0 or totalPaid >= price) then
        entry.paid = true
      end
      if info.isTip and addedCopper > 0 then
        printTipNotice(riderName, info, tipTotalSuffix(info, " in Recent Summons"))
      end
      if entry._statRec or isBillable(entry) then
        recordRideStats(entry)
      end
    elseif not wasPaid and price > 0 and totalPaid < price then
      OS.Print(
        "Warning: " .. riderName .. " traded " .. OS.FormatMoney(totalPaid, "0c")
          .. " (short of " .. OS.FormatMoney(price) .. "). Click Paid manually if accepted."
      )
    elseif not wasPaid and isPreSummon and ((price > 0 and totalPaid >= price) or (price == 0 and addedCopper > 0)) then
      entry.paid = true
      if price == 0 then
        printTipNotice(riderName, info, " — summon when ready.")
      elseif info.isTip then
        OS.Print("|cfffbbf24Pre-payment + tip received from " .. riderName .. " (+" .. OS.FormatMoney(info.tip, "0c") .. ") — summon when ready.|r")
      else
        OS.Print("Pre-payment received from " .. riderName .. " — summon when ready.")
      end
    elseif not wasPaid and ((price > 0 and totalPaid >= price and isPostSummon) or (price == 0 and ((addedCopper > 0 and isPostSummon) or stage == "arrived"))) then
      entry.paid = true
      entry.stage = "paid"
      sendEntryStage(entry, "paid")
      if info.isTip then
        printTipNotice(riderName, info, tipTotalSuffix(info))
      else
        OS.Print("Payment received from " .. riderName .. " — click Thank & Finish!")
      end
    elseif wasPaid and addedCopper > 0 then
      if entry._statRec then
        recordRideStats(entry)
      end
      if info.isTip then
        printTipNotice(riderName, info, tipTotalSuffix(info))
      end
    end
  end

  registerEvent("TRADE_SHOW", function()
    resetTradeState()
    if #Driver.queue == 0 then
      return
    end
    if isFunc(UnitName) then
      local ok, name, realm = pcall(UnitName, "NPC")
      if ok and (OS.IsSecret(name) or OS.IsSecret(realm)) then
        return
      end
    end
    local tradeState = Driver.tradeState
    tradeState.open = true
    if resolveTradeEntry() then
      emitChanged()
    elseif not tradeState.printed then
      if Driver._atAsked and (OS.Now() - Driver._atAsked.at) <= 3 then
        Driver._atAsked.came = true
        if #Driver.queue == 1 then
          local onlyEntry = findEntryById(Driver._atAsked.id)
          if onlyEntry then
            onlyEntry._atOpened = true
          end
        end
      end
      OS.After(0.15, retryResolveOpenTrade)
    end
  end)

  for _, evName in ipairs({ "TRADE_MONEY_CHANGED", "PLAYER_TRADE_MONEY", "TRADE_ACCEPT_UPDATE", "TRADE_TARGET_ITEM_CHANGED" }) do
    registerEvent(evName, onTradeMoneyUpdate)
  end

  registerEvent("TRADE_CLOSED", function()
    local tradeState = Driver.tradeState
    if tradeState.open then
      local now = OS.Now()
      local pendTrade = Driver._pendTrade
      tradeState.open = false
      tradeState.closedAt = now
      if pendTrade and (now < pendTrade.at or (now - pendTrade.at) > 2) then
        Driver._pendTrade = nil
        pendTrade = nil
      end
      local entry = tradeState.reqId and (findEntryById(tradeState.reqId) or tradeState.entry)
      if entry then
        local offered = clampFloor(tradeState.offered, 0)
        if offered > 0 or clampFloor(entry.price, 0) == 0 then
          Driver._pendTrade = { id = entry.id, entry = entry, offered = offered, at = now }
        elseif pendTrade and pendTrade.id == entry.id then
          Driver._pendTrade = nil
        end
      elseif not tradeState.printed and Driver._atAsked and Driver._atAsked.came == true and (now - Driver._atAsked.at) <= 10 then
        local askedEntry = findEntryById(Driver._atAsked.id)
        if askedEntry then
          askedEntry._atOpened = true
        end
      end
      emitChanged()
    end
  end)

  registerEvent("TRADE_REQUEST_CANCEL", function()
    local tradeState = Driver.tradeState
    local pendTrade = Driver._pendTrade
    local now = OS.Now()
    local hadTrade = tradeState.open or tradeState.closedAt > 0
    if pendTrade and (not tradeState.reqId or pendTrade.id == tradeState.reqId or now < pendTrade.at or (now - pendTrade.at) > 2) then
      Driver._pendTrade = nil
    end
    resetTradeState()
    if hadTrade then
      Driver.tradeState.closedAt = now
    end
    emitChanged()
  end)

  registerEvent("UI_INFO_MESSAGE", function(_, arg1, arg2)
    local tradeState = Driver.tradeState
    local pendTrade = Driver._pendTrade
    if not tradeState.open and not pendTrade and not tradeState.reqId then
      return
    end
    local msg = (isString(arg2) and not OS.IsSecret(arg2)) and arg2
      or ((isString(arg1) and not OS.IsSecret(arg1)) and arg1 or nil)
    if not msg then
      return
    end
    if msg == plainGlobal(_G.ERR_TRADE_CANCELLED, "Trade cancelled.") then
      if pendTrade and (not tradeState.open or pendTrade.id == tradeState.reqId) then
        Driver._pendTrade = nil
      end
      if not tradeState.open then
        tradeState.reqId = nil
        tradeState.entry = nil
      elseif not pendTrade or pendTrade.id == tradeState.reqId then
        tradeState.open = false
        tradeState.closedAt = OS.Now()
        tradeState.offered = 0
        tradeState.reqId = nil
        tradeState.entry = nil
      end
      emitChanged()
      return
    end
    if msg ~= plainGlobal(_G.ERR_TRADE_COMPLETE, "Trade complete.") then
      return
    end
    local now = OS.Now()
    local activeEntry, entry = nil, nil
    local addedCopper = 0
    local usePending = pendTrade
      and now >= pendTrade.at
      and (now - pendTrade.at) <= 5
      and (not tradeState.open or (pendTrade.id ~= tradeState.reqId and (now - pendTrade.at) <= 2 and clampFloor(pendTrade.offered, 0) > 0))
    if usePending then
      Driver._pendTrade = nil
      activeEntry = findEntryById(pendTrade.id)
      entry = activeEntry or pendTrade.entry
      addedCopper = clampFloor(pendTrade.offered, 0)
      if tradeState.reqId == pendTrade.id and not tradeState.open then
        tradeState.reqId = nil
        tradeState.entry = nil
      end
    else
      if pendTrade and pendTrade.id == tradeState.reqId then
        Driver._pendTrade = nil
      end
      if tradeState.open and not tradeState.reqId then
        resolveTradeEntry()
      end
      if not tradeState.reqId then
        return
      end
      if not tradeState.open and tradeState.closedAt and (now - tradeState.closedAt) > 5 then
        tradeState.reqId = nil
        tradeState.entry = nil
        return
      end
      addedCopper = clampFloor(tradeState.offered, 0)
      if tradeState.open and isFunc(GetTargetTradeMoney) then
        addedCopper = math.max(addedCopper, math.max(0, readTradeMoney(GetTargetTradeMoney) - readTradeMoney(GetPlayerTradeMoney)))
      end
      activeEntry = findEntryById(tradeState.reqId)
      entry = activeEntry or tradeState.entry
      tradeState.open = false
      tradeState.closedAt = (tradeState.closedAt > 0 and tradeState.closedAt or now)
      tradeState.reqId = nil
      tradeState.entry = nil
    end
    if not entry then
      return
    end
    applyTradeCompletion(entry, activeEntry, addedCopper)
    emitChanged()
  end)
end)()
