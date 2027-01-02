local _, OS = ...

-- ==== Module Setup, Imports & Runtime State ====

local Rider = {}
OS.Rider = Rider

local AdapterHost = OS.AdapterHost
local Places = OS.Places
local FairSort = OS.FairSort
local Str = OS.Str
local Num = OS.Num
local FormatMoney = OS.FormatMoney
local Key = OS.Key
local CleanName = OS.CleanName
local IsSecret = OS.IsSecret
local EnsureDB = OS.EnsureDB
local Print = OS.Print
local IsRestricted = OS.IsRestricted
local IsTestMode = OS.IsTestMode
local Now = OS.Now
local Epoch = OS.Epoch
local PlayerIsDead = OS.PlayerIsDead
local After = OS.After

local floor = math.floor
local max = math.max

local STAGE_RANK = {
  queued = 1,
  accepted = 2,
  invited = 3,
  ingroup = 4,
  summoning = 5,
  portal = 6,
  summon_accepted = 7,
  arrived = 8,
  paid = 9,
  done = 10,
}
Rider.STAGE_RANK = STAGE_RANK

Rider.active = nil
Rider.pendingInviteFrom = nil
Rider.pendingSummon = false
Rider.pendingSummonFrom = nil

local EMPTY = {}

local resendTimer, replyTimer, arrivalRecheckTimer, freeQrSummonTimer
local cascadeState, autoLeaveNext, autoLeaveTimer
local pendingAutoLeave = false
local pendingCancels = {}

-- Active trade session state tracked across TRADE_* and UI_INFO_MESSAGE events.
local tradeState = {
  open = false,
  partner = nil,
  isPeer = false,
  wOver = false,
  wStr = false,
  offered = 0,
  closedAt = 0,
}

-- ==== Core Helpers, Group Resolution & Summon Probes ====

local function getRiderDb()
  return OS.db and OS.db.rider
end

local function isFn(val)
  return type(val) == "function"
end

local function isTbl(val)
  return type(val) == "table"
end

local function isStr(val)
  return type(val) == "string"
end

local function emitRider()
  OS.Emit("RIDER_CHANGED")
end

local function emitDrivers()
  OS.Emit("DRIVERS_CHANGED")
end

local function clampNonNeg(val, cap)
  local n = max(0, floor(Num(val, 0)))
  return (cap and n > cap) and cap or n
end

local function stageRank(stage)
  return STAGE_RANK[Str(stage, ""):lower()] or 0
end

local function safeBool(fn)
  if not isFn(fn) then return false end
  local ok, res = pcall(fn)
  return not not (ok and not IsSecret(res) and res)
end

local function isInParty()
  return safeBool(IsInGroup)
end

local function isInRaid()
  return safeBool(IsInRaid)
end

local function isInAnyGroup()
  return isInParty() or isInRaid()
end

local function safeZoneText(fn)
  if isFn(fn) then
    local ok, res = pcall(fn)
    if ok then return Str(res, "") end
  end
  return ""
end

local function getGroupSize()
  local count = 40
  if isFn(GetNumGroupMembers) then
    local ok, res = pcall(GetNumGroupMembers)
    if ok and not IsSecret(res) and type(res) == "number" and res > 0 and res <= 40 then
      count = floor(res)
    end
  end
  return count
end

local function stripTrailingDash(str)
  return (str:gsub("%-+$", ""))
end

local function keysMatch(keyA, keyB)
  if not keyA or not keyB or keyA == "" or keyB == "" then return false end
  if keyA == keyB then return true end
  local cleanA, cleanB = stripTrailingDash(keyA), stripTrailingDash(keyB)
  if cleanA == "" or cleanB == "" then return false end
  if cleanA == cleanB then return true end
  if OS.PlayerRealm() == "" or cleanA:find(" ", 1, true) or cleanB:find(" ", 1, true) then
    return cleanA:gsub("%s+", "-") == cleanB:gsub("%s+", "-")
  end
  return false
end

local function findUnitInPrefix(prefix, limit, targetKey)
  local altTarget = OS.AltRealmlessKey(targetKey)
  for idx = 1, limit do
    local unit = prefix .. idx
    local unitKey = OS.UnitFullNameKey(unit)
    if unitKey then
      local altUnit = OS.AltRealmlessKey(unitKey)
      if keysMatch(unitKey, targetKey)
        or (altTarget and keysMatch(unitKey, altTarget))
        or (altUnit and keysMatch(altUnit, targetKey))
      then
        return unit
      end
    end
  end
end

local function findUnitToken(targetKey)
  if not targetKey or targetKey == "" then return nil end
  if isInRaid() then
    local unit = findUnitInPrefix("raid", getGroupSize(), targetKey)
    if unit then return unit end
  end
  return findUnitInPrefix("party", 4, targetKey)
end

local function charStorageKey()
  local nameKey, realm = Key(OS.PlayerName()), OS.PlayerRealm():lower()
  return (nameKey == "" and "default" or nameKey) .. "@" .. realm
end

local function resolveApi(tbl, method, fallback)
  return (isTbl(tbl) and isFn(tbl[method]) and tbl[method]) or (isFn(fallback) and fallback) or nil
end

local function cancelTimer(timer)
  if timer and isFn(timer.Cancel) then timer.Cancel() end
  return nil
end

local function hidePopups(popup1, popup2)
  local fn = not IsRestricted() and StaticPopup_Hide
  if isFn(fn) then
    pcall(fn, popup1)
    if popup2 then pcall(fn, popup2) end
  end
end

local function rawOrDisplayDriver(ride)
  return ride.rawDriver or ride.driver
end

local function sendArrivalSignal(ride, isLanded)
  return (isLanded and AdapterHost.SendLanded or AdapterHost.SendSummonAccepted)(
    ride.adapterId,
    rawOrDisplayDriver(ride),
    ride.id
  )
end

local function recordRideOnce(ride)
  if not ride._recorded and OS.RecordRide then
    ride._recorded = true
    OS.RecordRide()
  end
end

local function isDriverBlocked(name)
  return OS.Block and OS.Block.IsBlocked(name, "driver")
end

local function getSummonTimeLeft()
  local fn = resolveApi(C_SummonInfo, "GetSummonConfirmTimeLeft", GetSummonConfirmTimeLeft)
  if not fn then return nil end
  local ok, secs = pcall(fn)
  return (ok and not IsSecret(secs) and type(secs) == "number") and secs or nil
end

local function getSummonConfirmSummoner()
  local fn = resolveApi(C_SummonInfo, "GetSummonConfirmSummoner", GetSummonConfirmSummoner)
  if not fn then return nil end
  local ok, raw = pcall(fn)
  if ok and not IsSecret(raw) and isStr(raw) and raw ~= "" then
    local cleaned = CleanName((raw:gsub("%s*%(%*%)$", "")))
    return cleaned ~= "" and cleaned or nil
  end
  return nil
end

local function clearPendingSummon()
  Rider._st = cancelTimer(Rider._st)
  Rider._at = cancelTimer(Rider._at)
  Rider._sa = nil
  Rider._sp = false
  Rider.pendingSummon = false
  Rider.pendingSummonFrom = nil
end

-- Live internal hook: expires an unaccepted summon prompt after 120s (or re-arms if WoW still reports time left).
function Rider._es(expectedId, fromTimer)
  local active = Rider.active
  if not active
    or (expectedId and active.id ~= expectedId)
    or not Rider.pendingSummon
    or active.arrivalSent
    or (stageRank(active.stage) >= STAGE_RANK.arrived and active.stage ~= "paid")
  then
    return false
  end
  local timeLeft = not IsTestMode() and getSummonTimeLeft() or nil
  if fromTimer and timeLeft and timeLeft > 1 then
    Rider._as(active.id, timeLeft)
    return false
  end
  hidePopups("CONFIRM_SUMMON")
  clearPendingSummon()
  Print("Summon to " .. Str(active.dest, "destination") .. " expired after 120s - trip cancelled.")
  Rider.Cancel()
  return true
end

-- Live internal hook: arms the summon prompt expiry timer (clamped to 1..180s, default 120s).
function Rider._as(rideId, timeLeft)
  Rider._st = cancelTimer(Rider._st)
  local hasLeft = type(timeLeft) == "number" and timeLeft > 0
  local secs = hasLeft and math.min(180, max(1, timeLeft)) or 120
  Rider._sp = hasLeft
  Rider._sa = Now() + secs
  Rider._st = After(secs + 0.5, function()
    Rider._st = nil
    Rider._es(rideId, true)
  end)
end

local function probeActiveSummon()
  local active = Rider.active
  if not active
    or active.stage == "done"
    or active.arrivalSent
    or (stageRank(active.stage) >= STAGE_RANK.summon_accepted and active.stage ~= "paid" and not active.isMageScroll)
    or (stageRank(active.stage) >= STAGE_RANK.arrived and active.stage ~= "paid")
  then
    return false
  end
  local timeLeft = getSummonTimeLeft()
  if timeLeft and timeLeft > 0 then
    Rider.pendingSummon = true
    Rider.pendingSummonFrom = getSummonConfirmSummoner() or active.driver
    Rider._as(active.id, timeLeft)
    return true
  end
  return false
end

local function clearPendingPrompts(resetTradePeer)
  Rider.pendingInviteFrom = nil
  clearPendingSummon()
  if resetTradePeer then
    tradeState.isPeer = false
    tradeState.offered = 0
  end
end

local function cancelResendTimer()
  resendTimer = cancelTimer(resendTimer)
end

local function cancelArrivalRecheck()
  arrivalRecheckTimer = cancelTimer(arrivalRecheckTimer)
end

local function cancelFreeQrSummonTimer()
  freeQrSummonTimer = cancelTimer(freeQrSummonTimer)
end

local function cancelAutoLeaveCascade()
  autoLeaveTimer = cancelTimer(autoLeaveTimer)
  autoLeaveNext = nil
end

local function cancelBookingTimers()
  cancelResendTimer()
  cancelFreeQrSummonTimer()
  replyTimer = cancelTimer(replyTimer)
  Rider._atTimer = cancelTimer(Rider._atTimer)
end

-- Forward declarations for mutually recursive booking, persistence, and event helpers.
local tryNextCascadeDriver, armReplyTimer, armFreeQrSummonTimer, invalidateQuickBookCache
local checkArrival, saveActive, autoLeaveGroupAfterCancel, isDriverInGroup, checkGroupJoined

-- ==== Cooldowns, Cancellation, Persistence & Group Membership ====

local function lookupKeyOrAlt(tbl, key)
  local val = tbl[key]
  if val ~= nil then return val end
  local alt = OS.AltRealmlessKey(key)
  return alt and tbl[alt] or nil
end

local function clearKeyOrAlt(tbl, key)
  local removed = false
  if tbl[key] ~= nil then
    tbl[key] = nil
    removed = true
  end
  local alt = OS.AltRealmlessKey(key)
  if alt and tbl[alt] ~= nil then
    tbl[alt] = nil
    removed = true
  end
  return removed
end

local function cancelSumUnionPending(target)
  local adapter = AdapterHost and AdapterHost.Get("sumunion")
  return not not (adapter and isFn(adapter.CancelPendingReq) and adapter.CancelPendingReq(target))
end

local function pruneFreeCooldowns(nowEpoch)
  EnsureDB()
  local riderDb = getRiderDb()
  local map = riderDb.freeCooldown
  if not isTbl(map) then
    map = {}
    riderDb.freeCooldown = map
    return map, nil
  end
  local nextExp
  for driverKey, expVal in pairs(map) do
    local exp = clampNonNeg(expVal)
    if exp <= nowEpoch then
      map[driverKey] = nil
    elseif not nextExp or exp < nextExp then
      nextExp = exp
    end
  end
  return map, nextExp
end

local function isSumUnion(entry)
  return entry ~= nil and entry.adapterId == "sumunion"
end

local function priceZeroLabel(entry)
  return (entry and (entry.isQuickRide or entry.isMageScroll or entry.adapterId == "sumunion" or entry.adapterId == "wyft" or entry.gifted)) and "Free" or nil
end
Rider.PriceZeroLabel = priceZeroLabel

local function supportsNativeQuickRide(driver)
  if not driver or driver.quickRide ~= true then return false end
  if driver.adapterId == "native" then return true end
  if isTbl(driver.sources) then
    for idx = 1, #driver.sources do
      if driver.sources[idx] == "native" then return true end
    end
  end
  return false
end

local function isFreeQuickRide(ride)
  return ride ~= nil and ride.isQuickRide == true and clampNonNeg(ride.price) == 0
end

local function markFreeQrCooldown(ride)
  if not isFreeQuickRide(ride) or not ride.driverKey or ride.driverKey == "" then return end
  EnsureDB()
  local riderDb = getRiderDb()
  if not isTbl(riderDb.freeCooldown) then
    riderDb.freeCooldown = {}
  end
  riderDb.freeCooldown[ride.driverKey] = Epoch() + 600
  invalidateQuickBookCache()
end

local function notifyPaidQuickRide(dest)
  invalidateQuickBookCache()
  local _, destKey = Places.Normalize(dest)
  if destKey ~= "" then
    local locs = Rider.GetQuickBookLocations()
    for idx = 1, #locs do
      local loc = locs[idx]
      if loc.key == destKey then
        if loc.qrAvailable and not loc.qrIsFree and loc.qrPrice and loc.qrPrice > 0 then
          Print("Free Quick Ride unavailable — paid Quick Ride is " .. FormatMoney(loc.qrPrice) .. " (click again to book)")
        end
        break
      end
    end
  end
  emitDrivers()
end

local function queueWireCancel(ride)
  if not ride or not ride.id or not ride.driverKey or isSumUnion(ride) then return end
  local target = rawOrDisplayDriver(ride)
  local sent = not not AdapterHost.SendCancel(ride.adapterId, target, ride.id)
  local now = Now()
  local count = 0
  local oldestId, oldestTs
  for id, entry in pairs(pendingCancels) do
    if now - entry.ts > 180 then
      pendingCancels[id] = nil
    else
      count = count + 1
      if not oldestTs or entry.ts < oldestTs then
        oldestId, oldestTs = id, entry.ts
      end
    end
  end
  if count >= 16 and oldestId and not pendingCancels[ride.id] then
    pendingCancels[oldestId] = nil
  end
  pendingCancels[ride.id] = {
    id = ride.id,
    adapterId = ride.adapterId,
    target = target,
    driverKey = ride.driverKey,
    sent = sent,
    retries = 0,
    lastRetryAt = sent and now or 0,
    ts = now,
  }
end

local function retryWireCancel(entry, now)
  if AdapterHost.SendCancel(entry.adapterId, entry.target, entry.id) then
    entry.sent = true
    entry.retries = entry.retries + 1
    entry.lastRetryAt = now
  end
end

local function cleanupCancelledRide(ride, tryCascade, wasInGroup, hadSummon)
  local wasFree, dest = isFreeQuickRide(ride), ride.dest
  if isSumUnion(ride) then cancelSumUnionPending(rawOrDisplayDriver(ride)) end
  markFreeQrCooldown(ride)
  cancelBookingTimers()
  cancelArrivalRecheck()
  cancelAutoLeaveCascade()
  Rider.active = nil
  clearPendingPrompts(true)
  saveActive()
  if wasInGroup then autoLeaveGroupAfterCancel(wasInGroup, hadSummon) end
  emitRider()
  if tryCascade and cascadeState then
    if wasInGroup and isInAnyGroup() then
      if not IsTestMode() and getRiderDb() and getRiderDb().autoLeaveOnCancel then
        autoLeaveNext = { wasFree = wasFree, dest = dest }
        autoLeaveTimer = After(2, function()
          local nextInfo = autoLeaveNext
          autoLeaveNext, autoLeaveTimer = nil, nil
          if not nextInfo or Rider.active or not cascadeState then return end
          if not isInAnyGroup() then
            tryNextCascadeDriver()
          else
            cascadeState = nil
            if nextInfo.wasFree then notifyPaidQuickRide(nextInfo.dest) end
          end
        end)
      else
        cascadeState = nil
        if wasFree then notifyPaidQuickRide(dest) end
      end
    else
      tryNextCascadeDriver()
    end
  else
    if not tryCascade then cascadeState = nil end
    if wasFree then notifyPaidQuickRide(dest) end
  end
end

-- Snapshots only persisted active-ride fields into SavedVariables (transient auto-trade fields stay in memory).
local function cloneActive(src)
  local crew = {}
  if isTbl(src.crewKeys) then
    for crewKey, flag in pairs(src.crewKeys) do
      if flag then crew[crewKey] = true end
    end
  end
  return {
    id = src.id,
    driver = src.driver,
    rawDriver = rawOrDisplayDriver(src),
    driverKey = src.driverKey,
    adapterId = src.adapterId,
    dest = src.dest,
    destMapID = clampNonNeg(src.destMapID),
    price = src.price,
    requestedPrice = src.requestedPrice or src.price,
    maxPrice = src.maxPrice,
    priceVerified = not not src.priceVerified,
    paid = not not src.paid,
    status = src.status,
    stage = src.stage,
    queuePos = src.queuePos or 0,
    eta = src.eta or 0,
    epochTs = src.epochTs or Epoch(),
    acceptedAt = OS.OptNum(src.acceptedAt),
    expiresAt = Epoch() + 600,
    resent = not not src.resent,
    arrivalSent = not not src.arrivalSent,
    _arrivedLocal = src._arrivedLocal and true or nil,
    _needLanded = src._needLanded and true or nil,
    _needSummonAcc = src._needSummonAcc and true or nil,
    _testMode = src._testMode and true or nil,
    fromZone = src.fromZone or "",
    fromSubZone = src.fromSubZone or "",
    payee = src.payee,
    thanked = not not src.thanked,
    isQuickRide = not not src.isQuickRide,
    isMageScroll = not not src.isMageScroll,
    freePromised = not not src.freePromised,
    gifted = not not src.gifted,
    startedInGroup = not not src.startedInGroup,
    _recorded = not not src._recorded,
    crewKeys = crew,
  }
end

saveActive = function()
  EnsureDB()
  local riderDb = getRiderDb()
  if not isTbl(riderDb.activeByChar) then
    riderDb.activeByChar = {}
  end
  local storageKey = charStorageKey()
  if Rider.active then
    Rider.active.expiresAt = Epoch() + 600
    riderDb.activeByChar[storageKey] = cloneActive(Rider.active)
  else
    riderDb.activeByChar[storageKey] = nil
  end
end

function Rider.RestoreActive()
  EnsureDB()
  local riderDb = getRiderDb()
  if not isTbl(riderDb.activeByChar) then
    riderDb.activeByChar = {}
    return nil
  end
  local nowEpoch = Epoch()
  local byChar = riderDb.activeByChar
  for storageKey, saved in pairs(byChar) do
    if not isTbl(saved) or nowEpoch > Num(saved.expiresAt, 0) or saved.stage == "done" then
      byChar[storageKey] = nil
    end
  end
  local myKey = charStorageKey()
  local entry = byChar[myKey]
  if isTbl(entry) and entry.id and entry.driverKey then
    local timeout = entry.isQuickRide and 6 or (clampNonNeg(entry.queuePos) > 0 and 150 or 40)
    local elapsed = max(0, nowEpoch - Num(entry.epochTs, nowEpoch))
    local alreadyConfirmed = entry.priceVerified or stageRank(entry.stage) >= STAGE_RANK.ingroup
    if entry.status == "requested" and not alreadyConfirmed and elapsed > timeout then
      byChar[myKey] = nil
      return nil
    end
    local active = cloneActive(entry)
    active.expiresAt = Num(entry.expiresAt, nowEpoch + 600)
    if active.status == "requested" and alreadyConfirmed then
      active.status = "accepted"
    end
    cancelBookingTimers()
    Rider.active = active
    checkGroupJoined(active)
    if active.status == "requested" or (isSumUnion(active) and stageRank(active.stage) < STAGE_RANK.ingroup and not isDriverInGroup(active)) then
      local accAt = isSumUnion(active) and active.status == "accepted" and OS.OptNum(active.acceptedAt) or nil
      local remaining = isSumUnion(active) and active.status == "accepted"
        and (accAt and (65 - max(0, nowEpoch - accAt)) or (65 - elapsed))
        or (timeout - elapsed)
      armReplyTimer(active.id, max(1, remaining), active.isQuickRide)
    end
    probeActiveSummon()
    if isFreeQuickRide(active)
      and active.status == "accepted"
      and not active.arrivalSent
      and stageRank(active.stage) < STAGE_RANK.summon_accepted
      and not Rider.pendingSummon
    then
      local baseTs = OS.OptNum(active.acceptedAt) or Num(active.epochTs, nowEpoch)
      armFreeQrSummonTimer(active.id, max(1, 90 - max(0, nowEpoch - baseTs)))
    end
    emitRider()
    return Rider.active
  end
  return nil
end

local function isRidePeer(ride, name)
  if not ride then return false end
  local peerKey = Key(name)
  if peerKey == "" then return false end
  if keysMatch(peerKey, ride.driverKey) then return true end
  if isTbl(ride.crewKeys) then
    if ride.crewKeys[peerKey] then return true end
    for crewKey, flag in pairs(ride.crewKeys) do
      if flag and keysMatch(peerKey, crewKey) then return true end
    end
  end
  return false
end

local function hasPeerInGroupPrefix(ride, prefix, limit)
  for idx = 1, limit do
    local _, fullName = OS.UnitFullNameKey(prefix .. idx)
    if fullName and isRidePeer(ride, fullName) then return true end
  end
  return false
end

isDriverInGroup = function(ride)
  if not ride or not isInAnyGroup() then return false end
  if isInRaid() and hasPeerInGroupPrefix(ride, "raid", getGroupSize()) then return true end
  return hasPeerInGroupPrefix(ride, "party", 4)
end

local function leaveParty()
  if IsTestMode() then
    local fn = resolveApi(OS.TestMode, "SimulateLeave")
    if fn then return fn() end
    Print("[Test Mode] Simulated leaving party.")
    return true
  end
  if IsRestricted() then return false, "restricted" end
  local fn = resolveApi(C_PartyInfo, "LeaveParty", LeaveParty)
  if fn then return (pcall(fn)) end
  return false, "unavailable"
end

autoLeaveGroupAfterCancel = function(wasInGroup, hadSummon)
  if IsTestMode() or not wasInGroup or not (getRiderDb() and getRiderDb().autoLeaveOnCancel) or not isInAnyGroup() then
    return
  end
  if hadSummon then
    if not IsRestricted() then
      local cancelFn = resolveApi(C_SummonInfo, "CancelSummon", CancelSummon)
      if cancelFn then pcall(cancelFn) end
      hidePopups("CONFIRM_SUMMON")
    end
    After(0.2, function()
      if not Rider.active and isInAnyGroup() then
        local ok, err = leaveParty()
        if not ok and err == "restricted" then
          pendingAutoLeave = true
        end
      end
    end)
    return
  end
  local ok, err = leaveParty()
  if not ok and err == "restricted" then
    pendingAutoLeave = true
  end
end

local function cancelActiveRide(withAutoLeave)
  cancelBookingTimers()
  cancelArrivalRecheck()
  cancelAutoLeaveCascade()
  local active = Rider.active
  if not active then return false end
  local wasInGroup = withAutoLeave and isDriverInGroup(active) or false
  local hadSummon = Rider.pendingSummon
  local freeBeforeArrival = isFreeQuickRide(active) and not active.arrivalSent
  if freeBeforeArrival then markFreeQrCooldown(active) end
  if isSumUnion(active) then cancelSumUnionPending(rawOrDisplayDriver(active)) end
  queueWireCancel(active)
  Rider.active = nil
  clearPendingPrompts(true)
  saveActive()
  if withAutoLeave then autoLeaveGroupAfterCancel(wasInGroup, hadSummon) end
  emitRider()
  if withAutoLeave and freeBeforeArrival then emitDrivers() end
  return true
end

-- ==== Booking Timers, Group Join Sync & Direct Booking ====

armReplyTimer = function(rideId, timeout, isQuickRide)
  cancelTimer(replyTimer)
  replyTimer = After(timeout, function()
    local active = Rider.active
    if not active or active.id ~= rideId then return end
    if active.status ~= "requested" and not (isSumUnion(active) and stageRank(active.stage) < STAGE_RANK.ingroup and not isDriverInGroup(active)) then
      return
    end
    Print(isQuickRide
      and (active.driver .. " did not accept Quick Ride in time.")
      or (active.driver .. " did not reply within " .. floor(timeout) .. "s."))
    queueWireCancel(active)
    cleanupCancelledRide(active, true)
  end)
end

armFreeQrSummonTimer = function(rideId, delay)
  cancelFreeQrSummonTimer()
  freeQrSummonTimer = After(delay or 90, function()
    freeQrSummonTimer = nil
    local active = Rider.active
    if not active
      or active.id ~= rideId
      or not isFreeQuickRide(active)
      or active.arrivalSent
      or stageRank(active.stage) >= STAGE_RANK.summon_accepted
      or Rider.pendingSummon
    then
      return
    end
    Print(active.driver .. " did not summon within 90s.")
    local inGroup, hadSummon = isDriverInGroup(active), Rider.pendingSummon
    queueWireCancel(active)
    cleanupCancelledRide(active, true, inGroup, hadSummon)
  end)
end

checkGroupJoined = function(ride)
  if not ride then return false end
  local rank = stageRank(ride.stage)
  if (ride.status == "requested" or rank < STAGE_RANK.ingroup or Rider.pendingInviteFrom ~= nil) and isDriverInGroup(ride) then
    if ride.status == "requested" and ride.startedInGroup then
      return false
    end
    local changed = false
    local canClearCascade = not isFreeQuickRide(ride) and (isSumUnion(ride) or ride.priceVerified)
    if ride.status == "requested" then
      cancelBookingTimers()
      if isFreeQuickRide(ride) then
        armFreeQrSummonTimer(ride.id)
      elseif canClearCascade then
        cascadeState = nil
      end
      ride.status = "accepted"
      ride.acceptedAt = ride.acceptedAt or Epoch()
      changed = true
      if isSumUnion(ride) then ride.priceVerified = true end
    elseif canClearCascade then
      cancelBookingTimers()
      cascadeState = nil
    end
    if Rider.pendingInviteFrom ~= nil then
      Rider.pendingInviteFrom = nil
      changed = true
    end
    if ride.stage ~= "failed" and rank < STAGE_RANK.ingroup then
      ride.stage = "ingroup"
      changed = true
    end
    if changed then saveActive() end
    return changed
  end
  return false
end

local function armRequestTimers(rideId, targetInfo, req)
  cancelBookingTimers()
  local isQr = not not (req and req.isQuickRide)
  if not isQr and targetInfo and not isSumUnion(targetInfo) then
    resendTimer = After(8, function()
      local active = Rider.active
      if not active or active.id ~= rideId or active.status ~= "requested" or active.resent or isSumUnion(active) then
        return
      end
      active.resent = true
      saveActive()
      AdapterHost.SendRequest(targetInfo, req)
    end)
  end
  armReplyTimer(rideId, isQr and 6 or 40, isQr)
end

function Rider.BookDriver(driverInfo, fromCascade, opts)
  if not isTbl(driverInfo) or not driverInfo.name then return false, "invalid" end
  opts = isTbl(opts) and opts or EMPTY
  local isMageScroll = not not opts.isMageScroll
  if driverInfo.readOnly then
    Print(driverInfo.name .. " is a [Chat] listing. Use Whisper to contact manually.")
    return false, "readonly"
  end
  if driverInfo.state == "paused" then return false, "paused" end
  if not isMageScroll and driverInfo.warlockOpen == false then
    Print(driverInfo.name .. " only offers Mage Scroll Service.")
    return false, "mage_only"
  end
  local fullDriver = OS.FullName(driverInfo.rawName or driverInfo.name)
  local driverKey, selfKey = Key(fullDriver), Key(OS.PlayerName())
  if driverKey == "" or (selfKey ~= "" and driverKey == selfKey) or OS.IsSelf(fullDriver) then
    Print("You cannot book yourself.")
    return false, "self"
  end
  if isDriverBlocked(fullDriver) then
    Print(CleanName(fullDriver) .. " is on your blocklist.")
    return false, "blocked"
  end
  if PlayerIsDead() then
    Print("Cannot book a summon while dead or ghost.")
    return false, "dead"
  end
  if IsRestricted() then
    Print("Cannot book a summon while in combat or restricted.")
    return false, "combat"
  end
  local inGroup = isInAnyGroup()
  local startedInGroup = inGroup and findUnitToken(driverKey) ~= nil
  if inGroup and not startedInGroup then
    Print("Leave your current group before booking a summon with another driver.")
    return false, "in_group"
  end
  local isQuickRide = not not opts.isQuickRide
  local price = clampNonNeg((isQuickRide or isMageScroll) and opts.overridePrice ~= nil and opts.overridePrice or driverInfo.price)
  if isFn(AdapterHost.CanSendRequest) and not AdapterHost.CanSendRequest(driverInfo, isQuickRide, isMageScroll) then
    return false, "no_adapter"
  end
  if not fromCascade then
    cascadeState = nil
    cancelAutoLeaveCascade()
  end
  pendingAutoLeave = false
  if Rider.active then
    if stageRank(Rider.active.stage) < STAGE_RANK.arrived then
      cancelActiveRide(false)
    else
      cancelBookingTimers()
      cancelArrivalRecheck()
      cancelAutoLeaveCascade()
      Rider.active = nil
      clearPendingPrompts(true)
      saveActive()
    end
  end
  local fromZone, fromSubZone = safeZoneText(GetRealZoneText), safeZoneText(GetSubZoneText)
  local req = {
    id = OS.NewId(),
    dest = driverInfo.dest or "",
    destWire = driverInfo.destWire,
    price = price,
    isQuickRide = isQuickRide,
    isMageScroll = isMageScroll,
    fromZone = fromZone,
  }
  local sentOk, sentAdapterId, errReason = AdapterHost.SendRequest(driverInfo, req)
  if not sentOk then
    if errReason == "cooldown" then
      Print("Please wait before messaging " .. CleanName(fullDriver) .. " again.")
    elseif errReason == "rate_limit" then
      Print("Summoners Union request limit reached (5 per 10m). Try again shortly.")
    end
    return false, errReason or "send_failed"
  end
  local nowEpoch = Epoch()
  local freePromised = (driverInfo.quickRide == true or isMageScroll) and price == 0
  local adapterId = sentAdapterId or driverInfo.adapterId or "native"
  Rider.active = {
    id = req.id,
    driver = CleanName(fullDriver),
    rawDriver = fullDriver,
    driverKey = driverKey,
    adapterId = adapterId,
    dest = req.dest,
    destMapID = clampNonNeg(driverInfo.mapID),
    price = req.price,
    requestedPrice = req.price,
    maxPrice = opts.maxAcceptedPrice ~= nil and clampNonNeg(opts.maxAcceptedPrice) or nil,
    priceVerified = false,
    paid = false,
    isQuickRide = isQuickRide,
    isMageScroll = isMageScroll,
    freePromised = freePromised,
    gifted = false,
    startedInGroup = startedInGroup,
    _testMode = IsTestMode() and true or nil,
    status = "requested",
    stage = "queued",
    queuePos = 0,
    eta = 0,
    epochTs = nowEpoch,
    expiresAt = nowEpoch + 600,
    resent = false,
    arrivalSent = false,
    fromZone = fromZone,
    fromSubZone = fromSubZone,
    crewKeys = {},
  }
  EnsureDB()
  if OS.db.rider.bounty ~= nil and Rider.GetRideBounty() then
    Rider.CancelRideBounty("booked")
  end
  saveActive()
  local resendTarget = (not isQuickRide and adapterId ~= "sumunion")
    and { name = fullDriver, rawName = fullDriver, adapterId = adapterId, sources = driverInfo.sources }
    or nil
  armRequestTimers(req.id, resendTarget, req)
  emitRider()
  local testHook = IsTestMode() and resolveApi(OS.TestMode, "OnRiderBook")
  if testHook then pcall(testHook, driverInfo, req.dest, req.price, isQuickRide) end
  return true, Rider.active
end

function Rider.BookMageScroll(driverInfo)
  if not isTbl(driverInfo) or not driverInfo.name then return false, "invalid" end
  if driverInfo.readOnly then
    Print(driverInfo.name .. " is a [Chat] listing. Use Whisper to contact manually.")
    return false, "readonly"
  end
  if driverInfo.state ~= "open" and (driverInfo.mageScroll == true or driverInfo.warlockOpen == false) then
    Print(driverInfo.name .. " is currently unavailable for Mage Scroll Service.")
    return false, "paused"
  end
  if driverInfo.mageScroll ~= true then
    Print(driverInfo.name .. " does not offer Mage Scroll Service.")
    return false, "no_mage_scroll"
  end
  if isFn(OS.CanUseMageScroll) then
    local canUse, reason, cdLeft = OS.CanUseMageScroll()
    if not canUse then
      if reason == "not_mage" then
        Print("Only Mages can request Mage Scroll Service (Scroll of Liminal Passage).")
      elseif reason == "not_resting" then
        Print("You must be Resting in a city or inn to use Scroll of Liminal Passage.")
      elseif reason == "no_scroll" then
        Print("You need a Scroll of Liminal Passage in your bags.")
      elseif reason == "scroll_cd" then
        Print("Scroll of Liminal Passage is on cooldown (" .. clampNonNeg(cdLeft) .. "s left).")
      else
        Print("Cannot use Scroll of Liminal Passage right now.")
      end
      return false, reason or "unavailable"
    end
  end
  local loadItemFn = resolveApi(C_Item, "RequestLoadItemDataByID")
  if loadItemFn then pcall(loadItemFn, OS.LIMINAL_SCROLL_ID) end
  return Rider.BookDriver(driverInfo, false, {
    isMageScroll = true,
    overridePrice = clampNonNeg(driverInfo.magePrice),
  })
end

function Rider.BuildMageScrollMacro()
  local active = Rider.active
  if not active or not active.isMageScroll or IsTestMode() then return "" end
  local unit = findUnitToken(active.driverKey)
  if not unit then
    local rawKey = Key(active.rawDriver)
    if rawKey ~= "" and rawKey ~= active.driverKey then
      unit = findUnitToken(rawKey)
    end
  end
  if not unit and isInParty() and not isInRaid() and getGroupSize() == 2 then
    unit = "party1"
  end
  local scrollId = OS.LIMINAL_SCROLL_ID
  local itemName
  local getItemNameFn = resolveApi(C_Item, "GetItemNameByID")
  if getItemNameFn then
    local ok, name = pcall(getItemNameFn, scrollId)
    if ok and not IsSecret(name) and isStr(name) and name ~= "" then
      itemName = name
    end
  end
  if not itemName and isFn(GetItemInfo) then
    local ok, name = pcall(GetItemInfo, scrollId)
    if ok and not IsSecret(name) and isStr(name) and name ~= "" then
      itemName = name
    end
  end
  itemName = itemName or ("item:" .. tostring(scrollId))
  local prefix = "/stopmacro [combat]\n/dismount [mounted]\n"
  if unit then
    return prefix .. "/target [@" .. unit .. "]\n/use [@" .. unit .. "] " .. itemName
  end
  local safeName = OS.Sanitize(active.driver or "", 48):gsub("[%[%];]", "")
  return prefix .. (safeName ~= "" and ("/targetexact " .. safeName .. "\n") or "") .. "/use " .. itemName
end

function Rider.OnMageScrollClicked()
  local active = Rider.active
  if not active or not active.isMageScroll then return false, "no_active" end
  if IsTestMode() then
    local fn = resolveApi(OS.TestMode, "SimulateMageScroll")
    if fn then return fn() end
    return true
  end
  return true, "macro"
end

-- ==== QuickBook Cascade, Location Index & QuickRide ====

tryNextCascadeDriver = function()
  if not cascadeState or not isTbl(cascadeState.cands) then return false end
  local opts = cascadeState.opts or EMPTY
  local maxPrice = cascadeState.maxP
  local destKey = cascadeState.destKey
  local maxTries = cascadeState.maxT or 3
  if (cascadeState.tries or 0) >= maxTries then
    cascadeState = nil
    if opts.isFreeQr then notifyPaidQuickRide(destKey) end
    return false, "exhausted"
  end
  local drivers = AdapterHost.GetDrivers("", false)
  local byKey = {}
  for idx = 1, #drivers do
    local drv = drivers[idx]
    if drv then
      local drvKey = Key(drv.key or drv.name)
      if drvKey ~= "" then byKey[drvKey] = drv end
    end
  end
  local nowEpoch = Epoch()
  local freeCooldowns = opts.isFreeQr and pruneFreeCooldowns(nowEpoch) or nil
  while cascadeState.idx < #cascadeState.cands and (cascadeState.tries or 0) < maxTries do
    cascadeState.idx = cascadeState.idx + 1
    local cand = cascadeState.cands[cascadeState.idx]
    local candKey = Key(cand.key or cand.name)
    local live = lookupKeyOrAlt(byKey, candKey)
    if live
      and not live.readOnly
      and (opts.isMageScroll or live.warlockOpen ~= false)
      and live.state == "open"
      and (live.seats == nil or Num(live.seats, 1) > 0)
    then
      local livePrice = clampNonNeg(live.price)
      local qrOk = not opts.isQuickRide or (
        supportsNativeQuickRide(live)
        and Num(live.queue, 0) == 0
        and (
          (opts.isFreeQr and livePrice == 0 and ((freeCooldowns and lookupKeyOrAlt(freeCooldowns, candKey)) or 0) <= nowEpoch)
          or (not opts.isFreeQr and livePrice > 0)
        )
      )
      local effPrice = opts.isQuickRide and Num(opts.overridePrice, livePrice) or livePrice
      local liveDestKey = live.destKey
      if not liveDestKey or liveDestKey == "" then
        local _, normKey = Places.Normalize(live.dest)
        liveDestKey = normKey
      end
      if qrOk
        and (not destKey or liveDestKey == destKey)
        and (
          maxPrice == nil
          or (
            effPrice <= maxPrice
            and (
              opts.isQuickRide
              or maxPrice == 0
              or effPrice > 0
              or ((live.adapterId == "sumunion" or live.adapterId == "wyft") and effPrice == 0)
            )
          )
        )
      then
        local ok, res = Rider.BookDriver(live, true, opts)
        if ok then
          cascadeState.tries = (cascadeState.tries or 0) + 1
          Print("Trying next driver: " .. live.name .. ".")
          return true, res
        end
        if res == "dead" or res == "combat" or res == "in_group" then
          cascadeState = nil
          return false, res
        end
      end
    end
  end
  cascadeState = nil
  if opts.isFreeQr then notifyPaidQuickRide(destKey) end
  return false, "exhausted"
end

;(function()
  local qbCache = { entries = {}, count = 0 }
  local qrLetDown, qrHash = {}, {}

  local function resetQbCache(ver, hour, selfKey, faction, nextLdExp, nextFreeCdExp)
    qbCache.ver = ver
    qbCache.hour = hour
    qbCache.selfKey = selfKey
    qbCache.faction = faction
    qbCache.nextLdExp = nextLdExp
    qbCache.nextFreeCdExp = nextFreeCdExp
    qbCache.entries = {}
    qbCache.count = 0
  end

  invalidateQuickBookCache = function()
    resetQbCache(nil, nil, nil, nil, nil, nil)
  end

  for _, ev in ipairs({ "DRIVERS_CHANGED", "BLOCKLIST_CHANGED", "TESTMODE_CHANGED", "DB_READY" }) do
    OS.On(ev, invalidateQuickBookCache)
  end

  local function isFreeAdapterRide(driver)
    return driver
      and (driver.adapterId == "sumunion" or driver.adapterId == "wyft")
      and not driver.readOnly
      and clampNonNeg(driver.price) == 0
  end

  local function shuffleArray(list)
    for idx = #list, 2, -1 do
      local pick = math.random(1, idx)
      list[idx], list[pick] = list[pick], list[idx]
    end
  end

  local function startCascade(candidates, opts)
    opts = isTbl(opts) and opts or EMPTY
    local maxTries = opts.maxTries or 3
    local maxPrice = opts.maxAcceptedPrice
    local isQuickRide = not not opts.isQuickRide
    local filtered = {}
    for idx = 1, #candidates do
      local cand = candidates[idx]
      local effPrice = isQuickRide and Num(opts.overridePrice, cand.price) or Num(cand.price, 0)
      if maxPrice == nil or (effPrice <= maxPrice and (isQuickRide or maxPrice == 0 or effPrice > 0)) then
        filtered[#filtered + 1] = cand
      end
    end
    if #filtered == 0 then
      cascadeState = nil
      return false, "none"
    end
    cascadeState = {
      cands = filtered,
      idx = 0,
      tries = 0,
      maxT = maxTries,
      opts = opts,
      destKey = opts.exactDestKey,
      maxP = maxPrice,
    }
    for idx = 1, #filtered do
      if cascadeState.tries >= maxTries then break end
      cascadeState.idx = idx
      local ok, res = Rider.BookDriver(filtered[idx], true, opts)
      if ok then
        cascadeState.tries = cascadeState.tries + 1
        return true, res
      end
      if res == "dead" or res == "combat" or res == "in_group" then
        cascadeState = nil
        return false, res
      end
    end
    cascadeState = nil
    if opts.isFreeQr then notifyPaidQuickRide(opts.exactDestKey) end
    return false, "send_failed"
  end

  local function compareQrDrivers(a, b)
    local ldA, ldB = qrLetDown[a.key], qrLetDown[b.key]
    if ldA ~= ldB then return not ldA end
    local hashA, hashB = qrHash[a.key], qrHash[b.key]
    if hashA ~= hashB then return hashA < hashB end
    return a.key < b.key
  end

  local function matchesLocationFilter(loc, zone, needle)
    return loc.name:lower():find(needle, 1, true)
      or loc.key:find(needle, 1, true)
      or zone:lower():find(needle, 1, true)
  end

  local function buildLocationRow(bucket, nowEpoch, hour, filter, letDownMap, hasLetDown, isLetDownActive)
    local qrDrivers, qrCount, qrPrice, qrIsFree, qrAvailable, paidQrPrice = nil, 0, nil, false, false, nil
    if bucket.freeQr then
      qrDrivers = bucket.freeQr
      qrCount = #bucket.freeQr
      qrPrice = 0
      qrIsFree = true
      qrAvailable = true
      if bucket.paidQr then
        paidQrPrice = FairSort.QuickRidePrice(#bucket.paidQr, bucket.paidP)
      end
    elseif bucket.paidQr then
      qrDrivers = bucket.paidQr
      qrCount = #bucket.paidQr
      qrPrice = FairSort.QuickRidePrice(qrCount, bucket.paidP)
      qrAvailable = qrPrice ~= nil
    end
    if qrCount > 1 then
      for qIdx = 1, qrCount do
        local drvKey = qrDrivers[qIdx].key
        qrLetDown[drvKey] = hasLetDown and isLetDownActive(lookupKeyOrAlt(letDownMap, drvKey), nowEpoch)
        qrHash[drvKey] = FairSort.TieHash(drvKey, bucket.key, hour)
      end
      table.sort(qrDrivers, compareQrDrivers)
    end
    local norm = bucket.norm
    local normalWinTier, normalDrivers
    for tier = 1, 5 do
      if norm[tier] then
        normalWinTier, normalDrivers = tier, norm[tier]
        break
      end
    end
    if filter ~= "" and not matchesLocationFilter(bucket, bucket.zone, filter) then
      return nil, false
    end
    local canBookNormal = normalWinTier == 1 or normalWinTier == 2
    local normalTop, normalPenalized, normalHasValidPrice = normalDrivers[1], true, false
    if canBookNormal then
      local best, bestPen, bestHasPrice, bestPrice = nil, true, false, 0
      for dIdx = 1, #normalDrivers do
        local cand = normalDrivers[dIdx]
        local pen = hasLetDown and isLetDownActive(lookupKeyOrAlt(letDownMap, cand.key), nowEpoch)
        local price = clampNonNeg(cand.price)
        local hasPrice = price > 0 or isFreeAdapterRide(cand)
        if not best
          or (bestPen and not pen)
          or (bestPen == pen and ((not bestHasPrice and hasPrice) or (bestHasPrice == hasPrice and hasPrice and price < bestPrice)))
        then
          best, bestPen, bestHasPrice, bestPrice = cand, pen, hasPrice, price
        end
      end
      if best then
        normalTop, normalPenalized, normalHasValidPrice = best, bestPen, bestHasPrice
      end
    end
    local normalBookPrice = normalTop and clampNonNeg(normalTop.price) or 0
    local normalIsFree = canBookNormal and isFreeAdapterRide(normalTop) or false
    local allQrPenalized = qrAvailable and hasLetDown
    if allQrPenalized then
      for qIdx = 1, #qrDrivers do
        if not isLetDownActive(lookupKeyOrAlt(letDownMap, qrDrivers[qIdx].key), nowEpoch) then
          allQrPenalized = false
          break
        end
      end
    end
    local bestIsQr = qrAvailable and (
      not canBookNormal
      or not normalHasValidPrice
      or (normalPenalized and not allQrPenalized)
      or (normalPenalized == allQrPenalized and qrPrice <= normalBookPrice)
    )
    local tier1, tier2 = norm[1], norm[2]
    local openBookableCount, minQueue = #(tier1 or EMPTY) + #(tier2 or EMPTY), 0
    if openBookableCount > 0 then
      minQueue = 999
      for tier = 1, 2 do
        local list = norm[tier]
        if list then
          for dIdx = 1, #list do
            local q = Num(list[dIdx].queue, 0)
            if q < minQueue then minQueue = q end
          end
        end
      end
    end
    local winDrivers, allPenalized = bestIsQr and qrDrivers or normalDrivers, false
    if bestIsQr then
      allPenalized = allQrPenalized
    elseif canBookNormal then
      allPenalized = normalPenalized
    elseif hasLetDown then
      allPenalized = true
      for dIdx = 1, #winDrivers do
        if not isLetDownActive(lookupKeyOrAlt(letDownMap, winDrivers[dIdx].key), nowEpoch) then
          allPenalized = false
          break
        end
      end
    end
    return {
      key = bucket.key,
      name = bucket.name,
      ax = bucket.ax,
      ay = bucket.ay,
      availTier = bestIsQr and 1 or (normalWinTier + 1),
      bestIsQr = bestIsQr,
      qrAvailable = qrAvailable,
      qrCount = qrCount,
      qrPrice = qrPrice,
      qrIsFree = qrIsFree,
      paidQrPrice = paidQrPrice,
      qrDrivers = qrDrivers or {},
      normalWinTier = normalWinTier,
      normalTopDriver = normalTop,
      normalBookPrice = normalBookPrice,
      normalIsFree = normalIsFree,
      freeCount = bestIsQr and qrCount or #(tier1 or EMPTY),
      queuedCount = #(tier2 or EMPTY),
      busyCount = #(norm[3] or EMPTY),
      chatCount = #(norm[4] or EMPTY),
      pausedCount = #(norm[5] or EMPTY),
      openBookableCount = openBookableCount,
      minQueue = minQueue,
      displayPrice = bestIsQr and qrPrice or normalBookPrice,
      allPenalized = allPenalized,
      canBookNormal = canBookNormal,
      drivers = winDrivers,
    }, qrAvailable
  end

  function Rider.GetQuickBookLocations(opts)
    EnsureDB()
    local selfKey, faction = Key(OS.PlayerName()), OS.PlayerFaction()
    local filter = isTbl(opts) and Str(opts.filter, "") or ""
    if filter ~= "" then
      filter = filter:lower():match("^%s*(.-)%s*$") or ""
    end
    local nowEpoch, hour = Epoch(), OS.CurrentHour()
    local ver = isFn(AdapterHost.GetDriversVersion) and AdapterHost.GetDriversVersion() or nil
    if ver ~= nil then
      if qbCache.ver ~= ver
        or qbCache.hour ~= hour
        or qbCache.selfKey ~= selfKey
        or qbCache.faction ~= faction
        or (qbCache.nextLdExp ~= nil and nowEpoch >= qbCache.nextLdExp)
        or (qbCache.nextFreeCdExp ~= nil and nowEpoch >= qbCache.nextFreeCdExp)
      then
        resetQbCache(ver, hour, selfKey, faction, nil, nil)
        qrLetDown, qrHash = {}, {}
      end
      local hit = qbCache.entries[filter]
      if hit then return hit.list, hit.meta end
      local base = filter ~= "" and qbCache.entries[""]
      if base then
        local srcList, filtered, qrCount = base.list, {}, 0
        for idx = 1, #srcList do
          local loc = srcList[idx]
          local place = Places.ByKey(loc.key)
          if matchesLocationFilter(loc, place and place.zone or "", filter) then
            filtered[#filtered + 1] = loc
            if loc.qrAvailable then qrCount = qrCount + 1 end
          end
        end
        local meta = { totalLocations = #filtered, qrLocations = qrCount }
        if qbCache.count >= 16 then
          resetQbCache(ver, hour, selfKey, faction, qbCache.nextLdExp, qbCache.nextFreeCdExp)
        end
        qbCache.entries[filter] = { list = filtered, meta = meta }
        qbCache.count = qbCache.count + 1
        return filtered, meta
      end
    end
    local allDrivers = AdapterHost.GetDrivers("", false)
    local letDownMap = getRiderDb().letDown or EMPTY
    local isLetDownActive = FairSort.IsLetDownActive
    local nextLdExp, hasLetDown = nil, false
    for _, ts in pairs(letDownMap) do
      hasLetDown = true
      if type(ts) == "number" and isLetDownActive(ts, nowEpoch) then
        local exp = floor(ts) + 86401
        if not nextLdExp or exp < nextLdExp then nextLdExp = exp end
      end
    end
    local freeCooldowns, nextFreeCdExp = pruneFreeCooldowns(nowEpoch)
    local byDest, destOrder = {}, {}
    for idx = 1, #allDrivers do
      local drv = allDrivers[idx]
      if (selfKey == "" or drv.key ~= selfKey) and drv.warlockOpen ~= false then
        local destKey, destName = drv.destKey, drv.dest
        if not destKey or destKey == "" then
          destName, destKey = Places.Normalize(drv.dest)
        end
        if destKey and destKey ~= "" then
          local bucket = byDest[destKey]
          if not bucket then
            local place = Places.ByKey(destKey)
            local ax, ay = Places.MiniMapPos(place or destKey)
            bucket = {
              key = destKey,
              name = (place and place.name) or destName or destKey,
              zone = (place and place.zone) or "",
              ax = ax,
              ay = ay,
              norm = {},
            }
            byDest[destKey] = bucket
            destOrder[#destOrder + 1] = destKey
          end
          local hasSeats = drv.seats == nil or Num(drv.seats, 1) > 0
          if supportsNativeQuickRide(drv) and not drv.readOnly and drv.state == "open" and hasSeats and drv.queue == 0 then
            local price = clampNonNeg(drv.price)
            if price == 0 then
              if nextFreeCdExp == nil or (lookupKeyOrAlt(freeCooldowns, drv.key) or 0) <= nowEpoch then
                local list = bucket.freeQr or {}
                bucket.freeQr = list
                list[#list + 1] = drv
              end
            else
              local list, prices = bucket.paidQr or {}, bucket.paidP or {}
              bucket.paidQr, bucket.paidP = list, prices
              list[#list + 1], prices[#prices + 1] = drv, price
            end
          end
          local tier = drv.readOnly and 4
            or (drv.state == "open" and hasSeats and (drv.queue == 0 and 1 or 2))
            or (((drv.state == "open" and not hasSeats) or drv.state == "busy") and 3)
            or 5
          local list = bucket.norm[tier] or {}
          bucket.norm[tier] = list
          list[#list + 1] = drv
        end
      end
    end
    local rows, qrLocations = {}, 0
    for idx = 1, #destOrder do
      local row, isQr = buildLocationRow(byDest[destOrder[idx]], nowEpoch, hour, filter, letDownMap, hasLetDown, isLetDownActive)
      if row then
        if isQr then qrLocations = qrLocations + 1 end
        rows[#rows + 1] = row
      end
    end
    local sorted, meta = FairSort.SortLocations(rows), { totalLocations = #rows, qrLocations = qrLocations }
    -- Re-read drivers version because AdapterHost.GetDrivers can prune stale entries mid-call.
    if ver ~= nil then
      local latestVer = AdapterHost.GetDriversVersion()
      if latestVer ~= nil then
        if qbCache.ver ~= latestVer or qbCache.hour ~= hour or qbCache.selfKey ~= selfKey or qbCache.faction ~= faction or qbCache.count >= 16 then
          resetQbCache(latestVer, hour, selfKey, faction, nextLdExp, nextFreeCdExp)
        else
          qbCache.nextLdExp, qbCache.nextFreeCdExp = nextLdExp, nextFreeCdExp
        end
        qbCache.entries[filter] = { list = sorted, meta = meta }
        qbCache.count = qbCache.count + 1
      end
    end
    return sorted, meta
  end

  function Rider.QuickRideLocation(destKey, expectedPrice)
    local locs, loc = Rider.GetQuickBookLocations(), nil
    for idx = 1, #locs do
      if locs[idx].key == destKey then
        loc = locs[idx]
        break
      end
    end
    if not loc or not loc.qrAvailable then
      Print("No Quick Ride available for " .. Str(destKey, "location") .. ".")
      emitDrivers()
      return false, "no_quickride"
    end
    if expectedPrice ~= nil and loc.qrPrice > expectedPrice then
      Print("Quick Ride price changed to " .. FormatMoney(loc.qrPrice, "Free") .. " — click again to confirm.")
      emitDrivers()
      return false, "price_changed", loc.qrPrice
    end
    EnsureDB()
    local letDownMap = getRiderDb().letDown or EMPTY
    local isLetDownActive = FairSort.IsLetDownActive
    local nowEpoch = Epoch()
    local clean, penalized, qrDrivers, ordered = {}, {}, loc.qrDrivers or EMPTY, {}
    local hasLetDown = next(letDownMap) ~= nil
    for idx = 1, #qrDrivers do
      local drv = qrDrivers[idx]
      if hasLetDown and isLetDownActive(lookupKeyOrAlt(letDownMap, drv.key), nowEpoch) then
        penalized[#penalized + 1] = drv
      else
        clean[#clean + 1] = drv
      end
    end
    shuffleArray(clean)
    shuffleArray(penalized)
    for idx = 1, #clean do ordered[#ordered + 1] = clean[idx] end
    for idx = 1, #penalized do ordered[#ordered + 1] = penalized[idx] end
    return startCascade(ordered, {
      exactDestKey = destKey,
      overridePrice = loc.qrPrice,
      maxAcceptedPrice = loc.qrPrice,
      isQuickRide = true,
      isFreeQr = loc.qrIsFree,
      maxTries = 5,
    })
  end

  function Rider.QuickBookLocation(destKey, expectedPrice)
    EnsureDB()
    local drivers = AdapterHost.GetDrivers("", false)
    local selfKey = Key(OS.PlayerName())
    local freeQueue, queued = {}, {}
    local letDownMap = getRiderDb().letDown or EMPTY
    local nowEpoch = Epoch()
    for idx = 1, #drivers do
      local drv = drivers[idx]
      local drvDestKey = drv.destKey
      if not drvDestKey or drvDestKey == "" then
        local _, normKey = Places.Normalize(drv.dest)
        drvDestKey = normKey
      end
      if drvDestKey == destKey
        and not drv.readOnly
        and drv.warlockOpen ~= false
        and drv.state == "open"
        and (drv.seats == nil or Num(drv.seats, 1) > 0)
        and drv.key ~= selfKey
      then
        if Num(drv.queue, 0) == 0 then
          freeQueue[#freeQueue + 1] = drv
        else
          queued[#queued + 1] = drv
        end
      end
    end
    local hasLetDown = next(letDownMap) ~= nil
    local function sortBucket(list)
      if #list < 2 then return end
      local order, penalized, hasValidPrice, prices = {}, {}, {}, {}
      for idx = 1, #list do
        local drv = list[idx]
        order[drv] = idx
        penalized[drv] = hasLetDown and FairSort.IsLetDownActive(lookupKeyOrAlt(letDownMap, drv.key), nowEpoch)
        prices[drv] = clampNonNeg(drv.price)
        hasValidPrice[drv] = prices[drv] > 0 or isFreeAdapterRide(drv)
      end
      table.sort(list, function(a, b)
        if penalized[a] ~= penalized[b] then return not penalized[a] end
        if hasValidPrice[a] ~= hasValidPrice[b] then return hasValidPrice[a] end
        if hasValidPrice[a] and prices[a] ~= prices[b] then return prices[a] < prices[b] end
        return order[a] < order[b]
      end)
    end
    sortBucket(freeQueue)
    sortBucket(queued)
    for idx = 1, #queued do freeQueue[#freeQueue + 1] = queued[idx] end
    if #freeQueue == 0 then
      emitDrivers()
      return false, "none"
    end
    local top = freeQueue[1]
    if expectedPrice ~= nil and top.price > expectedPrice then
      Print("Price changed to " .. FormatMoney(top.price) .. " — click again to confirm.")
      emitDrivers()
      return false, "price_changed", top.price
    end
    return startCascade(freeQueue, {
      exactDestKey = destKey,
      maxAcceptedPrice = top.price,
      isQuickRide = false,
    })
  end
end)()

-- ==== Ride Lifecycle Actions, Trade Opening & Invite/Summon Acceptance ====

function Rider.Cancel()
  cascadeState = nil
  cancelAutoLeaveCascade()
  return cancelActiveRide(true)
end

function Rider.EndRide()
  local active = Rider.active
  if not active then return false end
  if active._needLanded and not active.arrivalSent and not isSumUnion(active) and not IsRestricted() then
    if sendArrivalSignal(active, 1) then
      active.arrivalSent = true
      active._needLanded = nil
    end
  end
  if stageRank(active.stage) < STAGE_RANK.arrived or (isFreeQuickRide(active) and not active.arrivalSent and not active._arrivedLocal) then
    return Rider.Cancel()
  end
  cascadeState = nil
  cancelAutoLeaveCascade()
  cancelBookingTimers()
  cancelArrivalRecheck()
  Rider.active = nil
  clearPendingPrompts(true)
  saveActive()
  emitRider()
  return true
end

function Rider.OpenTradeWithDriver()
  local active = Rider.active
  if not active then return false, "no_active" end
  if IsTestMode() then
    local fn = resolveApi(OS.TestMode, "SimulateTrade")
    if fn then return fn(rawOrDisplayDriver(active)) end
    Print("[Test Mode] Simulated opening trade with " .. Str(active.driver, "driver") .. " (" .. FormatMoney(active.price, priceZeroLabel(active)) .. ").")
    return true
  end
  if IsRestricted() then
    Print("Cannot open trade during combat.")
    return false, "combat"
  end
  local unitToken = (active.payee and active.payee ~= "")
    and findUnitToken(Key(active.payee))
    or findUnitToken(active.driverKey)
  if not unitToken and isTbl(active.crewKeys) then
    for crewKey, flag in pairs(active.crewKeys) do
      if flag then
        unitToken = findUnitToken(crewKey)
        if unitToken then break end
      end
    end
  end
  if not unitToken then
    Print(active.driver .. " is not in your party or raid.")
    return false, "not_in_group"
  end
  if isFn(CheckInteractDistance) then
    local ok, inRange = pcall(CheckInteractDistance, unitToken, 2)
    if not ok or IsSecret(inRange) or not inRange then
      Print(active.driver .. " is too far away to trade.")
      return false, "out_of_range"
    end
  end
  if not isFn(InitiateTrade) then return false, "unavailable" end
  -- Resets tradeGuardAt = 0 (the 0.5s attribution window), not tradeBlocked, before manual InitiateTrade.
  if isFn(OS.ClearAutoTradeGuard) then OS.ClearAutoTradeGuard() end
  if not pcall(InitiateTrade, unitToken) then return false, "trade_failed" end
  return true
end

function Rider.ScheduleAutoTrade(rideId, delay)
  Rider._atTimer = cancelTimer(Rider._atTimer)
  if IsTestMode() or not rideId then return end
  Rider._atTimer = After(delay or 2.5, function()
    Rider._atTimer = nil
    Rider.PumpAutoTrade(rideId)
  end)
end

function Rider.PumpAutoTrade(rideId)
  local active = Rider.active
  if IsTestMode() or not active or (rideId and active.id ~= rideId) then return false end
  if active.stage ~= "arrived" or active.paid or active.gifted or active._atOpened or clampNonNeg(active.price) <= 0 then
    return false
  end
  EnsureDB()
  if getRiderDb().autoTrade == false then return false end
  if isFn(OS.IsAutoTradeBlocked) and OS.IsAutoTradeBlocked() then return false end
  local now = Now()
  if not active._arrivedAt or now < active._arrivedAt then
    active._arrivedAt = now
  end
  if now >= active._arrivedAt and now - active._arrivedAt > 60 then return false end
  if now >= active._arrivedAt and now - active._arrivedAt < 2.5 then
    Rider.ScheduleAutoTrade(active.id, 2.5 - (now - active._arrivedAt))
    return false
  end
  if tradeState.open
    or (tradeState.closedAt > 0 and now >= tradeState.closedAt and now - tradeState.closedAt < 3)
    or IsRestricted()
    or PlayerIsDead()
    or OS.PlayerOnTaxi()
  then
    Rider.ScheduleAutoTrade(active.id, 1.5)
    return false
  end
  if (active._atTries or 0) >= 3 then return false end
  local unitToken = (active.payee and active.payee ~= "")
    and findUnitToken(Key(active.payee))
    or findUnitToken(active.driverKey)
  if not unitToken then
    Rider.ScheduleAutoTrade(active.id, 1.5)
    return false
  end
  local ok, reason = false, "unavailable"
  if isFn(OS.SafeInitiateTrade) then
    ok, reason = OS.SafeInitiateTrade(unitToken, true)
  end
  if ok then
    active._atTries = (active._atTries or 0) + 1
    active._atAt = now
    if active._atTries < 3 then
      Rider.ScheduleAutoTrade(active.id, 2.5)
    end
    return true
  elseif reason == "blocked" then
    return false
  end
  Rider.ScheduleAutoTrade(active.id, 1.5)
  return false
end

function Rider.AcceptPendingInvite()
  if not Rider.pendingInviteFrom then return false, "no_invite" end
  if IsTestMode() then
    local fn = resolveApi(OS.TestMode, "SimulateAccept")
    if fn then
      fn()
    else
      Print("[Test Mode] Simulated accepting invite from " .. Str(Rider.pendingInviteFrom, "driver") .. ".")
    end
    Rider.pendingInviteFrom = nil
    emitRider()
    return true
  end
  if IsRestricted() then return false, "restricted" end
  local acceptFn = resolveApi(C_PartyInfo, "AcceptGroup", AcceptGroup)
  if not acceptFn then return false, "unavailable" end
  if not pcall(acceptFn) then return false, "failed" end
  if Rider.active then Rider.active._acceptSentAt = Now() end
  if isFn(StaticPopup_FindVisible) then
    for _, popupName in ipairs({ "PARTY_INVITE", "PARTY_INVITE_XREALM" }) do
      local ok, dialog = pcall(StaticPopup_FindVisible, popupName)
      if ok and isTbl(dialog) then dialog.inviteAccepted = 1 end
    end
  end
  hidePopups("PARTY_INVITE", "PARTY_INVITE_XREALM")
  Rider.pendingInviteFrom = nil
  if Rider.active and stageRank(Rider.active.stage) < STAGE_RANK.invited then
    Rider.active.stage = "invited"
    saveActive()
  end
  emitRider()
  return true
end

local function scheduleArrivalRecheck(rideId)
  cancelArrivalRecheck()
  arrivalRecheckTimer = After(3, function()
    arrivalRecheckTimer = nil
    if Rider.pendingSummon then return end
    local active = Rider.active
    if not active or active.id ~= rideId or active.arrivalSent or stageRank(active.stage) < STAGE_RANK.summon_accepted then
      return
    end
    local moved = false
    local mapId, curX, curY = Places.Coords()
    if mapId > 0 and active.fromMapID and active.fromMapID > 0 then
      local dx, dy = curX - Num(active.fromX, 0), curY - Num(active.fromY, 0)
      if mapId ~= active.fromMapID or dx * dx + dy * dy >= 0.0004 then
        moved = true
      end
    end
    if not moved and isFn(CheckInteractDistance) then
      local unitToken = findUnitToken(active.driverKey)
      if unitToken then
        local ok, inRange = pcall(CheckInteractDistance, unitToken, 2)
        if ok and not IsSecret(inRange) and inRange then
          moved = true
        end
      end
    end
    if moved then checkArrival("INTRA_SUBZONE") end
  end)
end

local function onConfirmSummonHook()
  if Rider._ac then return end
  local active = Rider.active
  if not active or not Rider.pendingSummon or IsRestricted() or PlayerIsDead() then return end
  clearPendingSummon()
  cancelFreeQrSummonTimer()
  cascadeState = nil
  active.fromMapID, active.fromX, active.fromY = Places.Coords()
  local advancing = stageRank(active.stage) < STAGE_RANK.summon_accepted
  if advancing or active._needSummonAcc then
    if isSumUnion(active) or sendArrivalSignal(active) then
      active._needSummonAcc = nil
    else
      active._needSummonAcc = true
    end
  end
  if advancing then
    active.stage = active.paid and "paid" or "summon_accepted"
  end
  saveActive()
  scheduleArrivalRecheck(active.id)
  emitRider()
end

if isFn(hooksecurefunc) then
  local function onAcceptGroupHook()
    local active = Rider.active
    if active then active._acceptSentAt = Now() end
  end
  local function onDeclineGroupHook()
    if not Rider.pendingInviteFrom then return end
    Rider.pendingInviteFrom = nil
    local active = Rider.active
    if active and isSumUnion(active) and not isInAnyGroup() and not isDriverInGroup(active) then
      Print(active.driver .. "'s invite was declined.")
      cleanupCancelledRide(active, true)
      return
    end
    emitRider()
  end
  local function hookDual(tbl, method, globalFn, callback)
    if isTbl(tbl) and isFn(tbl[method]) then pcall(hooksecurefunc, tbl, method, callback) end
    if isFn(globalFn) then pcall(hooksecurefunc, method, callback) end
  end
  hookDual(C_SummonInfo, "ConfirmSummon", ConfirmSummon, onConfirmSummonHook)
  hookDual(C_PartyInfo, "AcceptGroup", AcceptGroup, onAcceptGroupHook)
  hookDual(C_PartyInfo, "DeclineGroup", DeclineGroup, onDeclineGroupHook)
end

function Rider.AcceptPendingSummon(autoConfirm)
  if not Rider.pendingSummon then return false, "no_summon" end
  if IsTestMode() then
    local fn = resolveApi(OS.TestMode, "SimulateSummon")
    if fn then
      fn()
    else
      Print("[Test Mode] Simulated accepting summon to " .. Str(Rider.active and Rider.active.dest, "destination") .. ".")
    end
    clearPendingSummon()
    if Rider.active then saveActive() end
    emitRider()
    return true
  end
  if IsRestricted() then return false, OS.InCombat() and "combat" or "restricted" end
  if PlayerIsDead() then return false, "dead" end
  local beforeLeft = getSummonTimeLeft()
  if (Rider._sp and beforeLeft and beforeLeft <= 0) or (Rider._sa and Now() >= Rider._sa) then
    Rider._es(Rider.active and Rider.active.id, false)
    return false, "expired"
  end
  if isFn(PlayerCanTeleport) then
    local ok, canPort = pcall(PlayerCanTeleport)
    if ok and not IsSecret(canPort) and not canPort then
      return false, "cannot_teleport"
    end
  end
  local confirmFn = resolveApi(C_SummonInfo, "ConfirmSummon", ConfirmSummon)
  if not confirmFn then return false, "unavailable" end
  local rideId = Rider.active and Rider.active.id or nil
  local destName = Str(Rider.active and Rider.active.dest, "destination")
  local ok
  if autoConfirm == true then
    -- Suppress the ConfirmSummon post-hook so MageScroll can distinguish immediate teleport vs secondary portal confirm.
    Rider._ac = true
    ok = pcall(confirmFn)
    Rider._ac = false
  else
    ok = pcall(confirmFn)
  end
  if not ok then return false, "failed" end
  if autoConfirm == true then
    local autoMsg = "Auto-accepted scroll teleport to "
    local afterLeft = getSummonTimeLeft()
    if beforeLeft and beforeLeft > 0 and (not afterLeft or afterLeft <= 0) then
      hidePopups("CONFIRM_SUMMON")
      onConfirmSummonHook()
      Print(autoMsg .. destName .. ".")
    else
      After(0.5, function()
        local active = Rider.active
        if not active
          or active.id ~= rideId
          or active.arrivalSent
          or (stageRank(active.stage) >= STAGE_RANK.arrived and active.stage ~= "paid")
        then
          return
        end
        local timeLeft = getSummonTimeLeft()
        if timeLeft and timeLeft > 0 then
          cancelArrivalRecheck()
          Rider.pendingSummon = true
          Rider.pendingSummonFrom = getSummonConfirmSummoner() or active.driver
          if active.stage == "summon_accepted" then active.stage = "portal" end
          Rider._as(active.id, timeLeft)
          Print("Click Accept Summon to finish teleporting to " .. Str(active.dest, "destination") .. ".")
          saveActive()
          emitRider()
        elseif Rider.pendingSummon then
          hidePopups("CONFIRM_SUMMON")
          onConfirmSummonHook()
          Print(autoMsg .. Str(active.dest, "destination") .. ".")
        end
      end)
    end
    return true
  end
  hidePopups("CONFIRM_SUMMON")
  onConfirmSummonHook()
  return true
end

function Rider.ToggleFav(driverName)
  local drvKey = Key(driverName)
  if drvKey == "" then return false end
  EnsureDB()
  local favs = getRiderDb().favs
  if not isTbl(favs) then
    favs = {}
    getRiderDb().favs = favs
  end
  if lookupKeyOrAlt(favs, drvKey) then
    clearKeyOrAlt(favs, drvKey)
    emitDrivers()
    return false
  end
  favs[drvKey] = true
  emitDrivers()
  return true
end

function Rider.ClearLetDown(driverName)
  EnsureDB()
  local letDown = getRiderDb().letDown
  if not isTbl(letDown) then return false end
  if driverName == nil then
    getRiderDb().letDown = {}
    emitDrivers()
    return true
  end
  local drvKey = Key(driverName)
  if drvKey ~= "" and clearKeyOrAlt(letDown, drvKey) then
    emitDrivers()
    return true
  end
  return false
end

-- ==== Lifecycle Maintenance & System Events ====

;(function()
  OS.On("DB_READY", Rider.RestoreActive)

  OS.On("DRIVER_UNREACHABLE", function(driverName)
    local active = Rider.active
    if not active or active.status ~= "requested" then return end
    local drvKey = Key(driverName)
    if drvKey == "" or not keysMatch(drvKey, active.driverKey) then return end
    Print(active.driver .. " is offline or unreachable.")
    cleanupCancelledRide(active, true)
  end)

  local function maintenanceTick()
    if not Rider.active and not pendingAutoLeave and next(pendingCancels) == nil then return end
    if Rider.active and Rider.pendingSummon and not IsTestMode() then
      local timeLeft = getSummonTimeLeft()
      if (Rider._sp and timeLeft and timeLeft <= 0) or (Rider._sa and Now() >= Rider._sa) then
        Rider._es(Rider.active.id, false)
      end
    end
    if Rider.active and stageRank(Rider.active.stage) < STAGE_RANK.ingroup and isInAnyGroup() and checkGroupJoined(Rider.active) then
      emitRider()
    end
    if IsRestricted() then return end
    local now = Now()
    for id, entry in pairs(pendingCancels) do
      if now - entry.ts > 180 then
        pendingCancels[id] = nil
      elseif not entry.sent and entry.retries < 3 then
        retryWireCancel(entry, now)
      end
    end
    if pendingAutoLeave then
      if Rider.active or not isInAnyGroup() or leaveParty() then
        pendingAutoLeave = false
      end
    end
    local active = Rider.active
    if active and not isSumUnion(active) then
      if active._needSummonAcc and not active.arrivalSent and not active._needLanded and sendArrivalSignal(active) then
        active._needSummonAcc = nil
        saveActive()
      end
      if active._needLanded and not active.arrivalSent and sendArrivalSignal(active, 1) then
        active.arrivalSent = true
        active._needLanded = nil
        saveActive()
        emitRider()
      end
    end
  end

  OS.RegisterEvent("PLAYER_REGEN_ENABLED", maintenanceTick)
  OS.RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED", function()
    maintenanceTick()
    if Rider.active then emitRider() end
  end)
  OS.Every(5, maintenanceTick)

  OS.On("BLOCKLIST_CHANGED", function()
    local active = Rider.active
    if active and stageRank(active.stage) < STAGE_RANK.arrived and isDriverBlocked(rawOrDisplayDriver(active)) then
      Print("Cancelled ride with blocked driver " .. active.driver .. ".")
      Rider.Cancel()
    end
  end)

  OS.RegisterEvent("CHAT_MSG_SYSTEM", function(_, msg)
    local active = Rider.active
    if not active or active.status ~= "requested" then return end
    local missing = OS.MatchPlayerNotFound(msg)
    if missing and keysMatch(Key(missing), active.driverKey) then
      Print(active.driver .. " is offline or unreachable.")
      cleanupCancelledRide(active, true)
    end
  end)

  local function onDeadOrAlive(event)
    if event == "PLAYER_DEAD" then clearPendingSummon() end
    if Rider.active then emitRider() end
  end
  for _, ev in ipairs({ "PLAYER_DEAD", "PLAYER_ALIVE", "PLAYER_UNGHOST" }) do
    OS.RegisterEvent(ev, onDeadOrAlive)
  end
end)()

-- ==== RIDE_EVENT Protocol Dispatcher ====

do
  local function qualifyRealm(ride, name)
    local full = OS.FullName(name)
    if full == "" or full:find("-", 1, true) then return full end
    local realm = ride and OS.FullName(ride.rawDriver or ""):match("^.-%-(.+)$") or nil
    return (realm and realm ~= "") and (full .. "-" .. realm) or full
  end

  local function addCrewKey(ride, name)
    if not ride or not name then return end
    local crewKey = Key(qualifyRealm(ride, name))
    if crewKey == "" or crewKey == ride.driverKey then return end
    if not isTbl(ride.crewKeys) then ride.crewKeys = {} end
    if ride.crewKeys[crewKey] then return end
    local count = 0
    for _ in pairs(ride.crewKeys) do count = count + 1 end
    if count < 6 then ride.crewKeys[crewKey] = true end
  end

  local function handleRideAccepted(active, ev)
    if active.priceVerified or active.status == "done" or stageRank(active.stage) >= STAGE_RANK.ingroup then
      return
    end
    local quotedRaw = OS.OptNum(ev.price)
    local requested = clampNonNeg(active.requestedPrice ~= nil and active.requestedPrice or active.price)
    if active.isQuickRide and requested > 0 and (quotedRaw == nil or quotedRaw < 0) then
      return
    end
    local quoted = (quotedRaw and quotedRaw >= 0) and math.min(999999999, floor(quotedRaw)) or 0
    local maxAllowed = (active.maxPrice ~= nil) and clampNonNeg(active.maxPrice) or requested
    local brokeFreePromise = active.freePromised and quoted > 0
    local strictCap = active.isQuickRide or active.isMageScroll or isSumUnion(active) or active.adapterId == "wyft"
    if brokeFreePromise
      or ((maxAllowed > 0 or strictCap) and quoted > maxAllowed)
      or (maxAllowed == 0 and not strictCap and quoted > 500000)
    then
      Print("Warning: " .. active.driver .. " quoted " .. FormatMoney(quoted) .. " (higher than allowed). Request cancelled.")
      local inGroup, hadSummon = isDriverInGroup(active), Rider.pendingSummon
      queueWireCancel(active)
      if not OS.InCombat() and isFn(StaticPopup_Hide) then
        pcall(StaticPopup_Hide, "PARTY_INVITE")
        pcall(StaticPopup_Hide, "PARTY_INVITE_XREALM")
      end
      cleanupCancelledRide(active, true, inGroup, hadSummon)
      return
    end
    local waitingSumUnionInvite = isSumUnion(active) and not isDriverInGroup(active)
    if waitingSumUnionInvite then
      cancelResendTimer()
      armReplyTimer(active.id, 65, false)
    else
      cancelBookingTimers()
    end
    active.status = "accepted"
    active.priceVerified = true
    active.acceptedAt = active.acceptedAt or Epoch()
    if stageRank(active.stage) < STAGE_RANK.accepted then
      active.stage = (isSumUnion(active) and Rider.pendingInviteFrom) and "invited" or "accepted"
    end
    if active.startedInGroup and isDriverInGroup(active) and stageRank(active.stage) < STAGE_RANK.ingroup then
      active.stage = "ingroup"
    end
    if isSumUnion(active) then
      active.price = requested
    elseif quoted > 0 or ((active.isQuickRide or ev.free or (quotedRaw ~= nil and quotedRaw == 0)) and quoted == 0) then
      active.price = quoted
    end
    if isFreeQuickRide(active) then
      armFreeQrSummonTimer(active.id)
    elseif not waitingSumUnionInvite then
      cascadeState = nil
    end
    active.eta = clampNonNeg(ev.eta, 3600)
    saveActive()
    Print(active.driver .. " accepted your ride (" .. FormatMoney(active.price, priceZeroLabel(active)) .. ").")
    emitRider()
  end

  local function handleRideDeclined(active, ev)
    local reason = OS.Sanitize(ev.reason, 32)
    if reason == "" then reason = "busy" end
    local rank = stageRank(active.stage)
    if reason == "kicked" then
      if rank >= STAGE_RANK.arrived then return end
    elseif rank >= STAGE_RANK.summoning then
      return
    end
    local wasRequested = active.status == "requested"
    if wasRequested and reason == "closed" and isFn(AdapterHost.List) then
      local adapters = AdapterHost.List()
      for idx = 1, #adapters do
        local adapter = adapters[idx]
        if adapter and AdapterHost.IsEnabled(adapter.id) and not adapter.readOnly then
          AdapterHost.RemoveDriver(adapter.id, active.rawDriver or active.driver)
        end
      end
    end
    Print(active.driver .. " declined: " .. reason .. ".")
    cleanupCancelledRide(active, wasRequested and reason ~= "kicked", isDriverInGroup(active), Rider.pendingSummon)
  end

  local function handleRideCancelled(active)
    if stageRank(active.stage) >= STAGE_RANK.arrived then return end
    Print(active.driver .. " cancelled the ride.")
    OS.PlayAlert("cancel")
    cleanupCancelledRide(active, active.status == "requested", isDriverInGroup(active), Rider.pendingSummon)
  end

  local function handleRideProgress(active, ev)
    if active.status == "requested" then
      cancelResendTimer()
      if not active.isQuickRide then
        armReplyTimer(active.id, 150, false)
      end
    end
    active.queuePos = clampNonNeg(ev.pos, 99)
    active.eta = clampNonNeg(ev.eta, 3600)
    saveActive()
    emitRider()
  end

  local function handleRideStage(active, ev)
    local stage = Str(ev.stage, ""):lower()
    if stage == "gift" or ev.free then
      active.price = 0
      if stage == "gift" then
        active.gifted = true
        saveActive()
        Print(active.driver .. " gifted your ride (Free)!")
        emitRider()
        return
      end
    end
    if ev.payee and ev.payee ~= "" and ev.payee ~= "g" then
      local fullPayee = qualifyRealm(active, ev.payee)
      active.payee = CleanName(fullPayee)
      addCrewKey(active, fullPayee)
    end
    if isTbl(ev.crew) then
      for idx = 1, #ev.crew do
        addCrewKey(active, ev.crew[idx])
      end
    elseif isStr(ev.crew) and ev.crew ~= "" then
      addCrewKey(active, ev.crew)
    end
    if stage == "done" then
      if stageRank(active.stage) < STAGE_RANK.accepted then return end
      cancelBookingTimers()
      cancelArrivalRecheck()
      cascadeState = nil
      if stageRank(active.stage) >= STAGE_RANK.arrived and not active._recorded and OS.RecordRide then
        active._recorded = true
        OS.RecordRide()
      end
      active.stage = "done"
      active.status = "done"
      clearPendingPrompts(true)
      Print("Summon completed with " .. active.driver .. " — click Finish.")
      saveActive()
    elseif stage == "failed" then
      if active.stage == "done"
        or active.arrivalSent
        or (stageRank(active.stage) >= STAGE_RANK.arrived and active.stage ~= "paid")
      then
        return
      end
      active.stage = "failed"
      cancelArrivalRecheck()
      clearPendingSummon()
      saveActive()
      Print("Summon failed with " .. active.driver .. ".")
    elseif stage ~= "" then
      -- Reject spoofed remote arrived updates before the local client has actually accepted or arrived.
      if stage == "arrived" and (
        (isFreeQuickRide(active) and not active.arrivalSent)
        or (not active.arrivalSent and not active._arrivedLocal and not active._testMode and stageRank(active.stage) < STAGE_RANK.summon_accepted)
      ) then
        return
      end
      local nextRank = stageRank(stage)
      if nextRank > 0 then
        if nextRank >= STAGE_RANK.accepted then
          if active.status == "requested" and (active.priceVerified or nextRank >= STAGE_RANK.ingroup) then
            cancelBookingTimers()
            active.status = "accepted"
            active.acceptedAt = active.acceptedAt or Epoch()
            if isFreeQuickRide(active) then
              armFreeQrSummonTimer(active.id)
            elseif isSumUnion(active) or active.priceVerified then
              cascadeState = nil
            end
          end
          if nextRank >= STAGE_RANK.ingroup and not isFreeQuickRide(active) and (isSumUnion(active) or active.priceVerified) then
            cascadeState = nil
          end
        end
        local prevRank = stageRank(active.stage)
        if nextRank >= prevRank
          or prevRank == 0
          or ((stage == "summoning" or stage == "portal") and prevRank < STAGE_RANK.summon_accepted)
        then
          active.stage = (active.paid and (stage == "summon_accepted" or stage == "arrived")) and "paid" or stage
          if prevRank < STAGE_RANK.arrived and active.stage == "arrived" then
            active._arrivedAt = active._arrivedAt or Now()
            if not active.paid and not active.gifted and clampNonNeg(active.price) > 0 and not IsTestMode() then
              OS.Rider.ScheduleAutoTrade(active.id, 2.5)
            end
          end
        end
        saveActive()
      end
    end
    emitRider()
  end

  OS.On("RIDE_EVENT", function(ev)
    if not isTbl(ev) then return end
    if ev.from and OS.Block and OS.Block.IsBlocked(ev.from, "driver") then return end
    local active = Rider.active
    local sumUnionAccept = active
      and isSumUnion(active)
      and active.status == "requested"
      and ev.adapterId == "sumunion"
      and ev.kind == "A"
      and ev.id == nil
    if not active or (not sumUnionAccept and ev.id ~= active.id) then
      if (ev.kind == "A" or ev.kind == "P" or ev.kind == "S") and ev.id and pendingCancels[ev.id] then
        local entry, now = pendingCancels[ev.id], Now()
        if now - entry.ts > 180 then
          pendingCancels[ev.id] = nil
        elseif keysMatch(Key(ev.from), entry.driverKey) and entry.retries < 3 and (now - entry.lastRetryAt) >= 5 then
          retryWireCancel(entry, now)
        end
      end
      return
    end
    local senderKey = Key(ev.from)
    if senderKey == "" or not keysMatch(senderKey, active.driverKey) then return end
    if ev.kind == "A" then
      handleRideAccepted(active, ev)
    elseif ev.kind == "N" then
      handleRideDeclined(active, ev)
    elseif ev.kind == "C" then
      handleRideCancelled(active)
    elseif ev.kind == "P" then
      handleRideProgress(active, ev)
    elseif ev.kind == "S" then
      handleRideStage(active, ev)
    else
      emitRider()
    end
  end)
end

-- ==== Invite, Group, Summon & MageScroll Events ====

do
  OS.RegisterEvent("PARTY_INVITE_REQUEST", function(_, sender)
    if IsSecret(sender) then return end
    if isDriverBlocked(sender) then return end
    local cleanSender, active = CleanName(sender), Rider.active
    if active and active.stage ~= "done" and isRidePeer(active, sender) then
      if isSumUnion(active) and stageRank(active.stage) < STAGE_RANK.ingroup then
        armReplyTimer(active.id, 65, false)
      end
      Rider.pendingInviteFrom = cleanSender
      OS.PlayAlert("invite")
      EnsureDB()
      if getRiderDb().autoAcceptInvite ~= false
        and not isInAnyGroup()
        and not IsRestricted()
        and not PlayerIsDead()
        and Rider.AcceptPendingInvite()
      then
        Print("Auto-accepted invite from " .. cleanSender .. ".")
        return
      end
      Print("Invite received from " .. cleanSender .. ". Click Accept Invite in OpenSummons.")
      emitRider()
    end
  end)

  OS.RegisterEvent("PARTY_INVITE_CANCEL", function()
    local hadPending = Rider.pendingInviteFrom ~= nil
    local active = Rider.active
    local closedSuffix = "'s invite was closed."
    if hadPending then Rider.pendingInviteFrom = nil end
    if active and isSumUnion(active) and not isInAnyGroup() and not isDriverInGroup(active) and (hadPending or active.stage == "invited") then
      local now = Now()
      if active._acceptSentAt and now >= active._acceptSentAt and now - active._acceptSentAt <= 2 then
        local rideId = active.id
        After(1, function()
          local cur = Rider.active
          if not cur or cur.id ~= rideId or not isSumUnion(cur) then return end
          if isInAnyGroup() or isDriverInGroup(cur) or stageRank(cur.stage) >= STAGE_RANK.ingroup then return end
          Print(cur.driver .. closedSuffix)
          cleanupCancelledRide(cur, true)
        end)
        if hadPending then emitRider() end
        return
      end
      Print(active.driver .. closedSuffix)
      cleanupCancelledRide(active, true)
      return
    end
    if hadPending then emitRider() end
  end)

  OS.RegisterEvent("GROUP_ROSTER_UPDATE", function()
    if not Rider.active and autoLeaveNext and not isInAnyGroup() then
      cancelAutoLeaveCascade()
      if cascadeState then tryNextCascadeDriver() end
      return
    end
    local active = Rider.active
    if active then
      if checkGroupJoined(active) then
        emitRider()
        return
      end
      local rank = stageRank(active.stage)
      if (rank >= STAGE_RANK.ingroup or active.stage == "failed") and rank < STAGE_RANK.summon_accepted and not isInAnyGroup() then
        queueWireCancel(active)
        cleanupCancelledRide(active, false)
        return
      end
      if active.isMageScroll and active.stage == "ingroup" and isInAnyGroup() then
        if Rider.pendingInviteFrom then Rider.pendingInviteFrom = nil end
        emitRider()
        return
      end
    end
    if Rider.pendingInviteFrom and isInAnyGroup() then
      Rider.pendingInviteFrom = nil
      emitRider()
    end
  end)

  OS.RegisterEvent("UNIT_NAME_UPDATE", function(_, unit)
    local active = Rider.active
    if not active or IsSecret(unit) or not isStr(unit) then return end
    -- Fast byte check ('p' = 112, 'r' = 114) to skip non-group unit updates without regex work.
    local firstByte = unit:byte(1)
    if (firstByte ~= 112 and firstByte ~= 114)
      or not (active.status == "requested" or stageRank(active.stage) < STAGE_RANK.ingroup or Rider.pendingInviteFrom ~= nil or (active.isMageScroll and active.stage == "ingroup"))
    then
      return
    end
    if (unit:match("^party%d+$") or unit:match("^raid%d+$")) and (checkGroupJoined(active) or (active.isMageScroll and active.stage == "ingroup")) then
      emitRider()
    end
  end)

  OS.RegisterEvent("CONFIRM_SUMMON", function()
    local activeRide = Rider.active
    if not activeRide
      or activeRide.stage == "done"
      or activeRide.arrivalSent
      or (stageRank(activeRide.stage) >= STAGE_RANK.arrived and activeRide.stage ~= "paid")
    then
      return
    end
    local summoner = getSummonConfirmSummoner()
    Rider._at = cancelTimer(Rider._at)
    Rider.pendingSummon = true
    Rider.pendingSummonFrom = summoner or activeRide.driver
    cancelArrivalRecheck()
    Rider._as(activeRide.id, getSummonTimeLeft())
    EnsureDB()
    local function notifyPrompt()
      OS.PlayAlert("summon")
      Print("Summon ready from " .. Str(Rider.pendingSummonFrom, activeRide.driver) .. "! Click Accept Summon to port to " .. activeRide.dest .. ".")
      emitRider()
    end
    -- Keep getRiderDb() unshadowed so MageScroll auto-accept reads OS.db.rider.autoAcceptMageScroll.
    if activeRide.isMageScroll
      and getRiderDb().autoAcceptMageScroll ~= false
      and not IsRestricted()
      and not PlayerIsDead()
      and (not summoner or isRidePeer(activeRide, summoner) or OS.IsSelf(summoner))
    then
      local function tryAutoConfirm(isRetry)
        Rider._at = nil
        if Rider.active ~= activeRide or not Rider.pendingSummon then return end
        if IsRestricted() or PlayerIsDead() then
          notifyPrompt()
          return
        end
        local timeLeft = getSummonTimeLeft()
        if not Rider._sp and timeLeft and timeLeft > 0 then
          Rider._as(activeRide.id, timeLeft)
        end
        local ok, reason = Rider.AcceptPendingSummon(true)
        if ok then return end
        if reason == "cannot_teleport" and not isRetry then
          Rider._at = After(0.3, function() tryAutoConfirm(true) end)
          return
        end
        if Rider.pendingSummon then notifyPrompt() end
      end
      Rider._at = After(0.2, tryAutoConfirm)
      return
    end
    notifyPrompt()
  end)

  OS.RegisterEvent("CANCEL_SUMMON", function()
    if not Rider.pendingSummon then return end
    clearPendingSummon()
    if Rider.active and (Rider.active.stage == "portal" or (Rider.active.isMageScroll and Rider.active.stage == "summon_accepted")) then
      Rider.active.stage = "ingroup"
      cancelArrivalRecheck()
      saveActive()
    end
    emitRider()
  end)

  OS.RegisterEvent("UNIT_SPELLCAST_SUCCEEDED", function(_, unit, arg2, arg3, _, arg5)
    if IsSecret(unit) or unit ~= "player" then return end
    local scrollSpell, optNum = OS.LIMINAL_SCROLL_SPELL, OS.OptNum
    if optNum(arg3) ~= scrollSpell and optNum(arg2) ~= scrollSpell and optNum(arg5) ~= scrollSpell then
      return
    end
    local active = Rider.active
    if not active or not active.isMageScroll or stageRank(active.stage) < STAGE_RANK.ingroup or stageRank(active.stage) >= STAGE_RANK.arrived then
      return
    end
    cascadeState = nil
    active.fromMapID, active.fromX, active.fromY = Places.Coords()
    active.stage = active.paid and "paid" or "summon_accepted"
    if isSumUnion(active) or sendArrivalSignal(active) then
      active._needSummonAcc = nil
    else
      active._needSummonAcc = true
    end
    saveActive()
    scheduleArrivalRecheck(active.id)
    emitRider()
  end)

  OS.RegisterEvent("PLAYER_UPDATE_RESTING", function()
    if Rider.active then emitRider() end
    emitDrivers()
  end)

  local function onBagOrCooldown()
    local active = Rider.active
    if active and active.isMageScroll and active.stage == "ingroup" then
      emitRider()
    end
  end
  OS.RegisterEvent("BAG_UPDATE_DELAYED", onBagOrCooldown)
  OS.RegisterEvent("SPELL_UPDATE_COOLDOWN", onBagOrCooldown)
end

-- ==== Zone Tracking & Arrival Detection ====

do
  local DUNGEON_GROUP = {
    ["aq20"] = "aq",
    ["aq40"] = "aq",
    ["molten core"] = "brm",
    ["blackwing lair"] = "brm",
    ["blackrock depths"] = "brm",
    ["blackrock spire"] = "brm",
  }

  local function clearFreeQrCooldown(ride)
    if not ride or not ride.driverKey or ride.driverKey == "" then return end
    local map = getRiderDb() and getRiderDb().freeCooldown
    if isTbl(map) and clearKeyOrAlt(map, ride.driverKey) then
      invalidateQuickBookCache()
    end
  end

  local function stripZoneName(raw)
    local cleaned = Str(raw, ""):gsub("\226\128\153", "'"):lower():gsub("['`]", ""):gsub("[%c%p]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    return (cleaned:gsub("^the%s+", ""))
  end

  checkArrival = function(event)
    local active = Rider.active
    if not active or active.arrivalSent or active._needLanded or stageRank(active.stage) < STAGE_RANK.summon_accepted then
      return
    end
    local realZone = safeZoneText(GetRealZoneText)
    local subZone = safeZoneText(GetSubZoneText)
    local currentPlace = Places.Current()
    local dest = Str(active.dest, "")
    if dest == "" then return end
    local matched = (currentPlace ~= "" and (Places.GoesTo(currentPlace, dest) or Places.GoesTo(dest, currentPlace)))
      or (subZone ~= "" and (Places.GoesTo(subZone, dest) or Places.GoesTo(dest, subZone)))
    if not matched then
      local destPlace = Places.Match(dest)
      local subPlace = subZone ~= "" and Places.Match(subZone) or nil
      local destGroup = destPlace and DUNGEON_GROUP[destPlace.key] or nil
      local subGroup = subPlace and DUNGEON_GROUP[subPlace.key] or nil
      local sameGroup = destGroup ~= nil and destGroup == subGroup
      local conflictSub = subPlace ~= nil and destPlace ~= nil and subPlace.key ~= destPlace.key and not sameGroup
      if sameGroup then
        matched = true
      elseif not conflictSub then
        if realZone ~= "" then
          if Places.GoesTo(realZone, dest) or Places.GoesTo(dest, realZone) then
            matched = true
          elseif destPlace and (destPlace.kind == "dungeon" or destPlace.kind == "raid") then
            local stripped = stripZoneName(realZone)
            if (destPlace._zoneStrip ~= "" and stripped == destPlace._zoneStrip)
              or (destGroup == "brm" and (stripped == "blackrock mountain" or stripped == "searing gorge"))
            then
              matched = true
            end
          end
        end
        if not matched and active.destMapID and active.destMapID > 0 then
          local mapId = Places.Coords()
          if mapId > 0 and mapId == active.destMapID then
            matched = true
          end
        end
      end
    end
    if not matched then return end
    if event ~= "PLAYER_ENTERING_WORLD"
      and event ~= "INTRA_SUBZONE"
      and active.fromZone
      and active.fromZone ~= ""
      and realZone == active.fromZone
      and subZone == (active.fromSubZone or "")
    then
      return
    end
    local firstArrival = stageRank(active.stage) < STAGE_RANK.arrived
    cancelArrivalRecheck()
    cancelFreeQrSummonTimer()
    clearPendingSummon()
    cascadeState = nil
    clearFreeQrCooldown(active)
    active._arrivedLocal = true
    if active.paid and stageRank(active.stage) < STAGE_RANK.paid then
      active.stage = "paid"
    elseif firstArrival then
      active.stage = "arrived"
      active._arrivedAt = active._arrivedAt or Now()
      if not active.gifted and clampNonNeg(active.price) > 0 and not IsTestMode() then
        OS.Rider.ScheduleAutoTrade(active.id, 2.5)
      end
    end
    if clampNonNeg(active.price) <= 0 or active.stage == "paid" then
      recordRideOnce(active)
    end
    if isSumUnion(active) or sendArrivalSignal(active, 1) then
      active.arrivalSent = true
      active._needLanded = nil
    else
      active.arrivalSent = false
      active._needLanded = true
    end
    saveActive()
    if firstArrival then
      OS.PlayAlert("arrived")
      if clampNonNeg(active.price) <= 0 then
        Print("Arrived at " .. active.dest .. "! " .. (priceZeroLabel(active) and "Free ride — click Thank & Leave when ready." or "Click Thank & Leave when ready."))
      else
        Print("Arrived at " .. active.dest .. "! Remember to pay " .. FormatMoney(active.price) .. " manually via trade.")
      end
    end
    emitRider()
  end

  for _, ev in ipairs({ "ZONE_CHANGED_NEW_AREA", "ZONE_CHANGED", "ZONE_CHANGED_INDOORS" }) do
    OS.RegisterEvent(ev, checkArrival)
  end

  OS.RegisterEvent("PLAYER_ENTERING_WORLD", function()
    local active = Rider.active
    if active and checkGroupJoined(active) then emitRider() end
    checkArrival("PLAYER_ENTERING_WORLD")
    local hadSummon = Rider.pendingSummon
    if probeActiveSummon() and not hadSummon then emitRider() end
    if Rider.active then
      local rideId = Rider.active.id
      After(2.5, function()
        local cur = Rider.active
        if cur and cur.id == rideId and not isInAnyGroup() then
          local rank = stageRank(cur.stage)
          if (rank >= STAGE_RANK.ingroup or cur.stage == "failed") and rank < STAGE_RANK.summon_accepted then
            queueWireCancel(cur)
            cleanupCancelledRide(cur, false)
          end
        end
      end)
    end
  end)
end

-- ==== Trade Monitoring & Payment Confirmation ====

;(function()
  local function resetTradeState()
    tradeState.open = false
    tradeState.partner = nil
    tradeState.isPeer = false
    tradeState.wOver = false
    tradeState.wStr = false
    tradeState.offered = 0
    tradeState.closedAt = 0
  end

  local function isUnknownName(name)
    if not name or name == "" then return true end
    local unk = OS.Plain(_G.UNKNOWNOBJECT)
    return (isStr(unk) and unk ~= "" and name == unk) or name == "Unknown"
  end

  local function resolveTradePartner()
    local active = Rider.active
    if not active or not tradeState.open or tradeState.partner ~= nil then return end
    local _, rawPartner = OS.UnitFullNameKey("NPC")
    local crossRealmFallback = false
    if isUnknownName(rawPartner) then
      rawPartner = nil
      local nameText = _G.TradeFrameRecipientNameText
      if isTbl(nameText) and isFn(nameText.GetText) then
        local ok, text = pcall(nameText.GetText, nameText)
        if ok and not IsSecret(text) and isStr(text) then
          local stripped, count = text:gsub("%s*%(%*%)$", "")
          if not isUnknownName(stripped) then
            rawPartner = stripped
            crossRealmFallback = count > 0
          end
        end
      end
    end
    if not rawPartner then return end
    local cleanPartner, partnerKey = CleanName(rawPartner), Key(rawPartner)
    if partnerKey == "" then return end
    local matched = false
    if crossRealmFallback then
      local function matchesShort(fullKey)
        if not fullKey or fullKey == "" then return false end
        local shortName = fullKey:match("^([^%-]+)%-")
        return (shortName and shortName == partnerKey) or fullKey == partnerKey
      end
      if matchesShort(active.driverKey) or (active.payee and active.payee ~= "" and matchesShort(Key(active.payee))) then
        matched = true
      elseif isTbl(active.crewKeys) then
        for crewKey, flag in pairs(active.crewKeys) do
          if flag and matchesShort(crewKey) then
            matched = true
            break
          end
        end
      end
    else
      matched = isRidePeer(active, rawPartner)
    end
    tradeState.partner = cleanPartner
    tradeState.isPeer = matched
    if matched then
      active._atOpened = true
      Rider._atTimer = cancelTimer(Rider._atTimer)
    end
    if not matched then
      if not tradeState.wStr then
        tradeState.wStr = true
        Print("Warning: Trading " .. cleanPartner .. ", who is NOT your driver (" .. active.driver .. ") or listed crew!")
      end
    else
      Print("Trade opened with " .. cleanPartner .. ". Agreed price: " .. FormatMoney(active.price, priceZeroLabel(active)) .. ((priceZeroLabel(active) and clampNonNeg(active.price) == 0) and "." or " (pay manually)."))
    end
  end

  local function getPlayerTradeMoney()
    if not isFn(GetPlayerTradeMoney) then return nil end
    local ok, amount = pcall(GetPlayerTradeMoney)
    return (ok and not IsSecret(amount)) and clampNonNeg(amount) or nil
  end

  local function onTradeUpdated()
    if not tradeState.open or not Rider.active then return end
    resolveTradePartner()
    if not tradeState.isPeer then return end
    local offered = getPlayerTradeMoney()
    if offered ~= nil then tradeState.offered = offered end
    if tradeState.wOver or offered == nil then return end
    local agreed = clampNonNeg(Rider.active.price, 999999999)
    if agreed > 0 and offered >= agreed * 3 then
      tradeState.wOver = true
      Print("Warning: You are offering " .. FormatMoney(offered) .. " — 3x or more above the agreed " .. FormatMoney(agreed) .. "!")
    end
  end

  OS.RegisterEvent("TRADE_SHOW", function()
    resetTradeState()
    if Rider.active then
      tradeState.open = true
      resolveTradePartner()
      if tradeState.partner == nil then
        if Rider.active._atAt and Now() >= Rider.active._atAt and Now() - Rider.active._atAt <= 3 then
          Rider.active._atOpened = true
          Rider._atTimer = cancelTimer(Rider._atTimer)
        end
        After(0.15, function()
          if tradeState.open and tradeState.partner == nil then
            resolveTradePartner()
          end
        end)
      end
    end
  end)

  for _, ev in ipairs({ "TRADE_MONEY_CHANGED", "PLAYER_TRADE_MONEY", "TRADE_ACCEPT_UPDATE", "TRADE_TARGET_ITEM_CHANGED" }) do
    OS.RegisterEvent(ev, onTradeUpdated)
  end

  OS.RegisterEvent("TRADE_CLOSED", function()
    if tradeState.open then
      local offered = getPlayerTradeMoney()
      if offered and offered > 0 then tradeState.offered = offered end
    end
    tradeState.open = false
    tradeState.closedAt = Now()
  end)

  OS.RegisterEvent("TRADE_REQUEST_CANCEL", function()
    local wasTracked = tradeState.open or tradeState.closedAt > 0
    resetTradeState()
    if wasTracked then tradeState.closedAt = Now() end
  end)

  OS.RegisterEvent("UI_INFO_MESSAGE", function(_, arg1, arg2)
    if not Rider.active then return end
    local completeMsg = OS.Plain(_G.ERR_TRADE_COMPLETE)
    if not isStr(completeMsg) or completeMsg == "" then completeMsg = "Trade complete." end
    local msg = (isStr(arg2) and not IsSecret(arg2)) and arg2 or ((isStr(arg1) and not IsSecret(arg1)) and arg1 or nil)
    if msg ~= completeMsg then return end
    if tradeState.open then
      resolveTradePartner()
      local offered = getPlayerTradeMoney()
      if offered ~= nil then tradeState.offered = offered end
    end
    if not tradeState.isPeer or not (tradeState.open or (tradeState.closedAt > 0 and (Now() - tradeState.closedAt) <= 5)) then
      return
    end
    local active = Rider.active
    local agreed = clampNonNeg(active.price, 999999999)
    local offered = clampNonNeg(tradeState.offered)
    local partnerName = tradeState.partner or active.driver
    tradeState.isPeer = false
    tradeState.offered = 0
    tradeState.closedAt = 0
    if agreed <= 0 or offered >= agreed then
      active.paid = true
      if stageRank(active.stage) >= STAGE_RANK.summon_accepted then
        if stageRank(active.stage) < STAGE_RANK.paid then
          active.stage = "paid"
          recordRideOnce(active)
          saveActive()
          Print("Payment trade completed with " .. partnerName .. ".")
          emitRider()
        end
      else
        saveActive()
        emitRider()
      end
    end
  end)
end)()

-- ==== Thank & Leave ====

function Rider.ThankAndLeave()
  local active = Rider.active
  if not active then return false end
  EnsureDB()
  if getRiderDb().autoThank ~= false and not active.thanked then
    local chatAdapter = AdapterHost.Get("chat")
    if chatAdapter and chatAdapter.SendWhisperSafe then
      local defaultThanks = OS.DEFAULTS.rider.thanksText
      local text = OS.FormatTemplate(
        OS.CleanTpl(getRiderDb().thanksText, 180, defaultThanks),
        {
          driver = active.driver,
          dest = active.dest,
          price = priceZeroLabel(active) and FormatMoney(active.price, "Free") or active.price,
        },
        180
      )
      if text == "" then text = defaultThanks end
      if text ~= "" and chatAdapter.SendWhisperSafe(rawOrDisplayDriver(active), text) then
        active.thanked = true
      end
    end
  end
  if IsTestMode() then
    leaveParty()
  elseif isInAnyGroup() then
    local ok, reason = leaveParty()
    if not ok and reason == "restricted" then
      Print("Finish combat before leaving party.")
      saveActive()
      emitRider()
      return false, "restricted"
    end
  end
  if stageRank(active.stage) >= STAGE_RANK.arrived then
    recordRideOnce(active)
  end
  Rider.EndRide()
  return true
end

-- ==== Ride Bounties, Test Reset & Expiry Tickers ====

do
  local function hasOpenDriver(destKey)
    return isFn(AdapterHost.HasOpenDriverFor) and AdapterHost.HasOpenDriverFor(destKey)
  end

  function Rider.GetRideBounty()
    EnsureDB()
    local riderDb = getRiderDb()
    local bounty = riderDb.bounty
    if not isTbl(bounty) or IsSecret(bounty) or Str(bounty.place, "") == "" then
      return nil
    end
    local ownerKey, faction = bounty.charKey, bounty.faction
    if (ownerKey ~= nil and Str(ownerKey, "") ~= charStorageKey())
      or IsSecret(faction)
      or (faction ~= nil and Str(faction, "") ~= OS.PlayerFaction())
    then
      return nil
    end
    local nowEpoch, createdAt = Epoch(), floor(Num(bounty.at, 0))
    local elapsed = max(0, nowEpoch - createdAt)
    if createdAt <= 0 or elapsed >= 1800 then
      riderDb.bounty = nil
      OS.Emit("DEMAND_CHANGED")
      return nil
    end
    bounty.minsLeft = max(1, math.ceil((1800 - elapsed) / 60))
    return bounty
  end

  function Rider.CancelRideBounty(reason)
    EnsureDB()
    local riderDb, bounty = getRiderDb(), Rider.GetRideBounty()
    if not bounty then
      -- Clear corrupt or secret bounty records without disturbing another character or faction's valid bounty.
      local raw = riderDb.bounty
      if raw ~= nil and (not isTbl(raw) or IsSecret(raw) or Str(raw.place, "") == "") then
        riderDb.bounty = nil
      end
      return false
    end
    local placeName, sends = OS.Sanitize(bounty.place, 32), clampNonNeg(bounty.sends)
    if sends > 0 and not IsTestMode() and not bounty._testMode then
      local lastAt = clampNonNeg(bounty.lastAt)
      if lastAt > clampNonNeg(riderDb.lastBountySentAt) then
        riderDb.lastBountySentAt = lastAt
      end
    end
    riderDb.bounty = nil
    if sends > 0 then
      if IsTestMode() then
        Print("[Test Mode] Cancelled ride request for " .. placeName .. ".")
      elseif isFn(AdapterHost.BroadcastBounty) then
        AdapterHost.BroadcastBounty(placeName, 0, 1)
      end
    end
    if reason == "driver_available" then
      Print("An open driver is now available for " .. placeName .. " — ride request cancelled.")
    end
    OS.Emit("DEMAND_CHANGED")
    return true
  end

  function Rider.RequestRideBounty(placeQuery, offeredCopper)
    if PlayerIsDead() then
      Print("Cannot request a ride while dead or ghost.")
      return false, "dead"
    end
    EnsureDB()
    local riderDb = getRiderDb()
    local place = (isFn(Places.Match) and Places.Match(placeQuery))
      or (isFn(Places.ByKey) and Places.ByKey(placeQuery))
      or nil
    if not place then
      Print("Choose a known destination to request a ride.")
      return false, "invalid_place"
    end
    local placeName, placeKey = OS.Sanitize(place.name, 32), place.key
    if placeName == "" then return false, "invalid_place" end
    if not IsTestMode() and hasOpenDriver(placeKey) then
      Print("An open driver is already available for " .. placeName .. ".")
      return false, "driver_available"
    end
    local parsedOffer, copper = OS.OptNum(offeredCopper), 10000
    if parsedOffer ~= nil and parsedOffer > 0 then
      copper = max(5000, math.min(500000, floor(parsedOffer)))
    end
    local nowEpoch, existing = Epoch(), Rider.GetRideBounty()
    local lastSent = existing and Num(existing.sends, 0) > 0 and clampNonNeg(existing.lastAt) or 0
    if not IsTestMode() then
      local savedLast = clampNonNeg(riderDb.lastBountySentAt)
      if savedLast > lastSent then lastSent = savedLast end
    end
    if lastSent > 0 then
      local elapsed = nowEpoch - lastSent
      if elapsed >= 0 and elapsed < 60 then
        local waitSec = 60 - elapsed
        Print("Please wait " .. waitSec .. "s before sending another ride request.")
        return false, "cooldown", waitSec
      end
    end
    local broadcastFn = isFn(AdapterHost.BroadcastBounty) and AdapterHost.BroadcastBounty
    if existing and Num(existing.sends, 0) > 0 and existing.placeKey ~= placeKey and not IsTestMode() and broadcastFn then
      broadcastFn(existing.place, 0, 1)
    end
    local bounty = {
      place = placeName,
      placeKey = placeKey,
      copper = copper,
      at = nowEpoch,
      sends = 0,
      lastAt = 0,
      minsLeft = 30,
      charKey = charStorageKey(),
      faction = OS.PlayerFaction(),
      _testMode = IsTestMode() or nil,
    }
    riderDb.bounty = bounty
    if IsTestMode() then
      bounty.sends = 1
      bounty.lastAt = nowEpoch
      Print("[Test Mode] Ride request saved locally: " .. placeName .. " for " .. FormatMoney(copper) .. ".")
    elseif broadcastFn then
      local sentCount = broadcastFn(placeName, copper, 30)
      if sentCount and sentCount > 0 then
        bounty.sends = 1
        bounty.lastAt = nowEpoch
        riderDb.lastBountySentAt = nowEpoch
      end
      Print("Requested a ride to " .. placeName .. " (" .. FormatMoney(copper) .. ").")
    end
    OS.Emit("DEMAND_CHANGED")
    return true, bounty
  end

  OS.On("DRIVERS_CHANGED", function()
    if IsTestMode() or not getRiderDb() or getRiderDb().bounty == nil then return end
    local bounty = Rider.GetRideBounty()
    if bounty and hasOpenDriver(bounty.placeKey or bounty.place) then
      Rider.CancelRideBounty("driver_available")
    end
  end)

  function Rider.ResetTestState()
    cancelBookingTimers()
    cancelArrivalRecheck()
    cancelAutoLeaveCascade()
    cascadeState = nil
    clearPendingPrompts(true)
    Rider.active = nil
  end

  OS.Every(30, function()
    local active = Rider.active
    if active and Epoch() > Num(active.expiresAt, 0) then
      Rider.ResetTestState()
      saveActive()
      emitRider()
    end
  end)

  OS.Every(60, function()
    if IsTestMode() or not getRiderDb() or getRiderDb().bounty == nil or PlayerIsDead() then return end
    local bounty = Rider.GetRideBounty()
    if not bounty then return end
    if hasOpenDriver(bounty.placeKey or bounty.place) then
      Rider.CancelRideBounty("driver_available")
      return
    end
    local sends = clampNonNeg(bounty.sends)
    if sends >= 6 then return end
    local nowEpoch = Epoch()
    if nowEpoch - clampNonNeg(bounty.lastAt) >= (sends == 0 and 60 or 300) and isFn(AdapterHost.BroadcastBounty) then
      local minsLeft = max(1, math.ceil((1800 - max(0, nowEpoch - floor(Num(bounty.at, nowEpoch)))) / 60))
      local sentCount = AdapterHost.BroadcastBounty(bounty.place, bounty.copper, minsLeft)
      if sentCount and sentCount > 0 then
        bounty.sends = sends + 1
        bounty.lastAt = nowEpoch
        bounty.minsLeft = minsLeft
        getRiderDb().lastBountySentAt = nowEpoch
        OS.Emit("DEMAND_CHANGED")
      end
    end
  end)
end

-- ==== Next-Action HUD Button Plan ====

;(function()
  local TruncUtf8 = OS.TruncUtf8

  local function makePlan(kind, title, sub, enabled, macro)
    if macro ~= nil then
      return { kind = kind, title = title, sub = sub, macro = macro, enabled = enabled, isMageScroll = true }
    end
    return { kind = kind, title = title, sub = sub, enabled = enabled }
  end

  local function makeIdlePlan(enabled)
    return makePlan("quickride_menu", "Quick Ride Summons", "Select bookings with fair drivers", enabled)
  end

  local IDLE_PLAN_ENABLED = makeIdlePlan(true)
  local IDLE_PLAN_DISABLED = makeIdlePlan(false)

  local function canActNow()
    return not (IsRestricted() or PlayerIsDead())
  end

  function Rider.NextButtonPlan()
    local canUseScrollFn, active = OS.CanUseMageScroll, Rider.active
    if not active then
      return canActNow() and IDLE_PLAN_ENABLED or IDLE_PLAN_DISABLED
    end
    local rank, price = stageRank(active.stage), floor(Num(active.price, 0))
    if Rider.pendingSummon then
      return makePlan("summon", "Accept Summon to " .. TruncUtf8(active.dest, 22), "Click to teleport now", canActNow())
    end
    if Rider.pendingInviteFrom then
      return makePlan("invite", "Accept Invite from " .. TruncUtf8(active.driver, 22), "Click to join summoning group", canActNow())
    end
    if active.stage == "arrived" and price > 0 then
      local payee = (active.payee and active.payee ~= "") and active.payee or active.driver
      return makePlan(
        "trade",
        "Open Trade with " .. TruncUtf8(payee, 18) .. " (" .. FormatMoney(active.price) .. ")",
        "Click to open trade & pay manually",
        canActNow()
      )
    end
    if rank >= STAGE_RANK.paid or (active.stage == "arrived" and price <= 0) then
      return makePlan(
        "thanks",
        active.thanked and "Finish Ride" or ("Thank " .. TruncUtf8(active.driver, 18) .. " & Leave"),
        "Click to thank & leave group",
        canActNow()
      )
    end
    if active.stage == "summon_accepted" then
      return makePlan("wait", "Teleporting to " .. TruncUtf8(active.dest, 22), "Arriving shortly", false)
    end
    if active.stage == "failed" then
      return makePlan("wait", "Summon failed - waiting retry", Str(active.driver, "Driver") .. " will retry or cancel", false)
    end
    if active.isMageScroll and active.stage == "ingroup" then
      local actNow, canUse, reason, cdLeft = canActNow(), true, nil, 0
      if not IsTestMode() and isFn(canUseScrollFn) then
        canUse, reason, cdLeft = canUseScrollFn()
      end
      if actNow and canUse then
        return makePlan(
          "mage_scroll",
          "Teleport to " .. TruncUtf8(active.dest, 20),
          "Click: targets " .. TruncUtf8(active.driver, 16) .. " & uses Scroll of Liminal Passage",
          true,
          Rider.BuildMageScrollMacro()
        )
      end
      local sub
      if not canUse then
        if reason == "not_resting" then
          sub = "Return to a City or Inn (must be Resting)"
        elseif reason == "no_scroll" then
          sub = "No Scroll of Liminal Passage in bags"
        elseif reason == "scroll_cd" then
          sub = "Scroll on cooldown (" .. clampNonNeg(cdLeft) .. "s left)"
        elseif reason == "not_mage" then
          sub = "Scroll of Liminal Passage requires Mage class"
        end
      end
      sub = sub or (not actNow and "Paused during combat" or ("Use scroll from bags to teleport to " .. TruncUtf8(active.dest, 18)))
      return makePlan("mage_scroll", "Teleport to " .. TruncUtf8(active.dest, 20), sub, false, "")
    end
    if active.stage == "ingroup" or rank >= STAGE_RANK.summoning then
      return makePlan("wait", "In group - waiting for portal...", Str(active.driver, "Driver") .. " is preparing your summon", false)
    end
    local qPrefix = Num(active.queuePos, 0) > 0 and ("Q#" .. floor(active.queuePos) .. " - ") or ""
    return makePlan("wait", "Waiting for " .. TruncUtf8(active.driver, 20) .. "'s invite...", qPrefix .. "waiting for invite", false)
  end
end)()
