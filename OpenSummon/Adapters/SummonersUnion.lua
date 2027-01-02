-- Adapters/SummonersUnion.lua — Clean-room interop adapter for The Summoners Union (SUMUNION v1).
-- Protocol credit: The Summoners Union (MIT License, Copyright (c) 2026 OrganicCarrots).
-- Implemented independently from scratch; zero third-party source copied and never reads third-party SavedVariables.

local _, OS = ...

-- ==== Module State & Constants ====

-- Cohesive mutable state shared with HandleMessage (keeps HandleMessage well below Lua 5.1's 60-upvalue limit).
-- adapter.stats MUST keep live table identity with state.stats; mutate counters in place only.
local state = {
  listed = false,
  lastAdvMsg = nil,
  lastOwnOnMsg = nil,
  pendingOwnEchoes = 0,
  lastOwnOnSentAt = -999,
  lastAdvAt = -30,
  tsuConflict = false,
  pendingAdv = nil,
  advTimer = nil,
  seenDrivers = {},
  suppressOn = {},
  probedDrivers = {},
  pendingReq = {},
  reqByRider = {},
  globalReqs = {},
  stats = { rx = 0, tx = 0, dropped = 0 },
}

local adapter = {
  id = "sumunion",
  label = "Summoners Union (SUMUNION)",
  prefix = "SUMUNION",
  enabledDefault = true,
  readOnly = false,
  supportsQuickRide = false,
  stats = state.stats,
}

local REFUSAL_TTLS = {
  WRONG_PASSWORD = 600,
  CHANNEL_PASSWORD_REQUEST = 600,
  CHANNEL_FULL = 600,
  BANNED = 600,
  THROTTLED = 30,
  NOT_ALLOWED_IN_CHANNEL = 600,
  MUTED = 300,
  NO_CHAT_PERMISSION = 300,
  INVALID_NAME = 600,
}

-- Host, channel lifecycle, and reachability state
local host = nil
local lastFaction = ""
local lastOwnEchoAt = 0
local lastOtherHeardAt = 0
local pendingLeave = false
local retryJoin = false
local loginDeferred = false
local loginSettled = false
local refusedUntil = 0
local channelCapHit = false
local refusedReason = nil
local needsManualJoin = false
local loginSettleTimer = nil
local retrySettleTimer = nil

-- TX pacer, dedup, rate-limit, and silent cross-ruleset probe state
local lastTxAt = -10
local txTimes = {}
local whisperQueue = {}
local pacerTimer = nil
local mapCounts = {}
local reqTimes = {}
local reqCooldowns = {}
local okByReqId = {}
local okByRider = {}
local rawHits = {}
local advLimits = {}
local probeQueue = {}
local probeTimer = nil

-- Forward declarations for mutually referenced local helpers
local checkFactionReset
local ensureChannelJoined
local drainOutbox
local syncShift

-- ==== Type, Safe-Call & Map Utilities ====

local function isTable(v)
  return type(v) == "table"
end

-- Runs a WoW API safely and returns nil on error, secret value, or false/nil result.
local function safeCall(fn, arg1)
  if type(fn) ~= "function" then
    return nil
  end
  local ok, res
  if arg1 ~= nil then
    ok, res = pcall(fn, arg1)
  else
    ok, res = pcall(fn)
  end
  return ok and not OS.IsSecret(res) and res or nil
end

local function isEnabled()
  return host and host.IsEnabled(adapter.id) or false
end

local function isBroadcasting()
  local driver = OS.Driver
  return driver and type(driver.IsBroadcasting) == "function" and driver.IsBroadcasting() or false
end

local function recordDrop()
  state.stats.dropped = state.stats.dropped + 1
end

local function emitNetworksChanged()
  OS.Emit("NETWORKS_CHANGED")
end

local function cancelTimer(timer)
  if timer and type(timer.Cancel) == "function" then
    timer.Cancel()
  end
  return nil
end

local function trim(s)
  return s:match("^%s*(.-)%s*$") or ""
end

local function getChannelId()
  return OS.GetChannelIdByName("SummonersUnion")
end

local function isBlocked(name, role)
  return OS.Block and OS.Block.IsBlocked(name, role or "any") or false
end

local function normChannelName(name)
  return trim(OS.Str(name, ""):gsub("^%d+%.%s*", "")):lower()
end

local function canonKey(name)
  local key = OS.Key(name)
  return key ~= "" and key:gsub("%s+", "-"):gsub("%-$", "") or ""
end

-- Sanitizes wire fields to printable ASCII without SUMUNION delimiters (^, |, ~) or repeated spaces.
local function cleanField(raw, maxLen)
  local s = OS.Str(raw, "")
  if s == "" then
    return ""
  end
  if s:find("[^ -\\%]_-{}]") or s:find("  ", 1, true) or s:byte(1) == 32 or s:byte(-1) == 32 then
    s = trim(
      s:gsub("\226\128[\152\153]", "'")
        :gsub("\226\128[\147\148]", "-")
        :gsub("[^ -\\%]_-{}]", " ")
        :gsub("%s+", " ")
    )
  end
  return maxLen and #s > maxLen and trim(s:sub(1, maxLen)) or s
end

-- Compares ~= nil (not == true) because legacy IsAddOnLoaded can return 1 while safeCall maps false/secret to nil.
local function isTsuLoaded()
  return safeCall(isTable(C_AddOns) and C_AddOns.IsAddOnLoaded or IsAddOnLoaded, "TheSummonersUnion") ~= nil
end

-- Never leave the shared channel when the standalone addon is co-loaded.
local function leaveChannelIfOwned()
  if not OS.IsTestMode() and not isTsuLoaded() and getChannelId() > 0 then
    OS.LeaveChan("SummonersUnion")
  end
end

local function hideChannel()
  OS.HideAddonChannel("SummonersUnion")
end

-- Compacts a rolling timestamp array in place to avoid GC churn on hot paths.
local function pruneWindow(arr, win, now)
  local writeIdx = 0
  for idx = 1, #arr do
    local ts = arr[idx]
    arr[idx] = nil
    if now >= ts and now - ts < win then
      writeIdx = writeIdx + 1
      arr[writeIdx] = ts
    end
  end
end

local function resetMap(tbl)
  mapCounts[tbl] = nil
  return {}
end

-- Bounded TTL map insertion (cap 250): expires stale entries first, then evicts the oldest key if still full.
local function putTimed(tbl, key, val, ttl, now)
  if tbl[key] == nil then
    local count = (mapCounts[tbl] or 0) + 1
    if count >= 250 then
      local live, oldestKey, oldestTs = 0, nil, nil
      for k, entry in pairs(tbl) do
        local ts = isTable(entry) and entry.ts or entry
        if type(ts) ~= "number" or now < ts or now - ts >= ttl then
          tbl[k] = nil
        else
          live = live + 1
          if not oldestTs or ts < oldestTs then
            oldestTs, oldestKey = ts, k
          end
        end
      end
      if live >= 250 and oldestKey then
        tbl[oldestKey] = nil
        live = live - 1
      end
      count = live + 1
    end
    mapCounts[tbl] = count
  end
  tbl[key] = val
end

local function isActiveEntry(tbl, key, now, ttl)
  local ts = tbl[key]
  if ts and now >= ts and now - ts < (ttl or 1800) then
    return 1
  end
  tbl[key] = nil
end

local function normTarget(raw)
  local name = OS.CleanName(raw)
  if name == "" then
    return "", ""
  end
  local compact = OS.CompactTarget
  if name:find("-", 1, true) and type(compact) == "function" then
    local shortened = compact(name)
    if shortened ~= "" then
      name = shortened
    end
  end
  return name, canonKey(raw)
end

-- ==== Channel Join, Login Settle & Refusal Recovery ====

local function clearRetryTimers()
  retryJoin = false
  loginDeferred = false
  loginSettleTimer = cancelTimer(loginSettleTimer)
  retrySettleTimer = cancelTimer(retrySettleTimer)
end

local function clearRefusal()
  refusedUntil = 0
  channelCapHit = false
  needsManualJoin = false
  refusedReason = nil
end

local function resetReachProofs()
  lastOwnEchoAt = 0
  lastOtherHeardAt = 0
end

adapter.ClearRefusal = clearRefusal

function adapter.ActiveChannelName()
  return "SummonersUnion"
end

adapter.ResetReachProofs = resetReachProofs

function adapter.NeedsManualJoin()
  return needsManualJoin == true and getChannelId() <= 0
end

local function refusalState()
  if channelCapHit then
    return true, refusedReason or "CHANNEL_FULL"
  end
  if refusedUntil > 0 then
    if OS.Now() < refusedUntil then
      return true, refusedReason or "refused"
    end
    refusedUntil = 0
    refusedReason = nil
  end
  return false
end

local function areServerChannelsReady()
  local readyFn = OS.AreServerChannelsReady
  return readyFn and readyFn() or false
end

local function onLoginSettle()
  if loginDeferred then
    loginDeferred = false
    loginSettled = true
    loginSettleTimer = cancelTimer(loginSettleTimer)
    retrySettleTimer = cancelTimer(retrySettleTimer)
    if ensureChannelJoined() > 0 then
      emitNetworksChanged()
    end
  end
end

local function markChannelCap(notify)
  channelCapHit = true
  refusedReason = "CHANNEL_FULL"
  refusedUntil = OS.Now() + 600
  if notify then
    OS.NoteChannelCapHit()
  end
  emitNetworksChanged()
end

ensureChannelJoined = function()
  if OS.IsTestMode() or not isEnabled() then
    clearRetryTimers()
    return 0, "disabled"
  end
  local faction = OS.PlayerFaction()
  if faction ~= "A" and faction ~= "H" then
    retryJoin = true
    return 0, "no_faction"
  end
  checkFactionReset()
  local chanId = getChannelId()
  if chanId > 0 then
    clearRetryTimers()
    clearRefusal()
    loginSettled = true
    hideChannel()
    return chanId
  end
  if needsManualJoin then
    return 0, "manual_join"
  end
  local refused, reason = refusalState()
  if refused then
    return 0, reason
  end
  -- Defer joining until /1 and /2 settle so the addon channel never steals low server channel slots.
  if loginDeferred or (not loginSettled and not areServerChannelsReady()) then
    retryJoin = true
    loginDeferred = true
    if not loginSettleTimer then
      loginSettleTimer = OS.After(8, function()
        loginSettleTimer = nil
        onLoginSettle()
      end)
    end
    return 0, "login_deferred"
  end
  if OS.IsChanBlocked() then
    retryJoin = true
    return 0, "restricted"
  end
  local joinedId, joinErr = OS.JoinChan("SummonersUnion")
  if joinedId and joinedId > 0 then
    clearRetryTimers()
    clearRefusal()
    loginSettled = true
    hideChannel()
    return joinedId
  end
  if joinErr == "channel_cap" then
    markChannelCap(false)
    return 0, "channel_cap"
  end
  retryJoin = true
  return 0
end

-- ==== Wire Allowlist, TX Pacer & Outbox ====

-- Enforces strict outbound allowlist: only summon advert/request/accept frames may ever leave on SUMUNION.
local function sendRaw(msg, dist, target, now)
  if type(msg) ~= "string" or #msg == 0 or #msg > 255
    or not (
      (dist == "CHANNEL" and (msg == "1~S~off" or msg:sub(1, 7) == "1~S~on~"))
      or (dist == "WHISPER" and (msg == "1~S~ok" or msg:sub(1, 8) == "1~S~req~"))
    )
  then
    return false, "wire_blocked"
  end
  local ok, err = OS.SendAddonMsg("SUMUNION", msg, dist, target)
  if ok then
    lastTxAt = now
    txTimes[#txTimes + 1] = now
    state.stats.tx = state.stats.tx + 1
  end
  return ok, err
end

-- Conservative budget when co-resident with the standalone addon (8/60s @ 1.5s) vs standalone (19/60s @ 1.2s).
local function txLimits()
  if isTsuLoaded() then
    return 8, 1.5
  end
  return 19, 1.2
end

local function schedulePacer(delay)
  if not pacerTimer then
    local _, minGap = txLimits()
    pacerTimer = OS.After(math.max(0.05, OS.Num(delay, minGap)), function()
      pacerTimer = nil
      drainOutbox()
    end)
  end
end

-- Coalesces queued whispers by key ("req:<driver>" / "ok:<rider>") up to a cap of 12.
local function enqueueWhisper(queueKey, msg, target, reqId)
  for idx = 1, #whisperQueue do
    local item = whisperQueue[idx]
    if item.k == queueKey then
      item.m = msg
      item.t = target
      item.tr = 0
      item.rid = reqId
      return true
    end
  end
  if #whisperQueue >= 12 then
    return false
  end
  whisperQueue[#whisperQueue + 1] = { k = queueKey, m = msg, t = target, tr = 0, rid = reqId }
  return true
end

function adapter.CancelPendingOk(selfOrTarget, maybeTarget)
  local key = canonKey(selfOrTarget == adapter and maybeTarget or selfOrTarget)
  if key == "" then
    return false
  end
  local queueKey = "ok:" .. key
  local removed = false
  for idx = #whisperQueue, 1, -1 do
    local item = whisperQueue[idx]
    if item.k == queueKey then
      local rid = item.rid
      if rid and rid ~= "" then
        okByReqId[rid] = nil
      end
      table.remove(whisperQueue, idx)
      removed = true
    end
  end
  if removed then
    okByRider[key] = nil
  end
  return removed
end

function adapter.CancelPendingReq(selfOrTarget, maybeTarget)
  local key = canonKey(selfOrTarget == adapter and maybeTarget or selfOrTarget)
  if key == "" then
    return false
  end
  local queueKey = "req:" .. key
  local removed = false
  for idx = #whisperQueue, 1, -1 do
    if whisperQueue[idx].k == queueKey then
      table.remove(whisperQueue, idx)
      removed = true
    end
  end
  state.pendingReq[key] = nil
  if removed then
    reqCooldowns[key] = nil
  end
  return removed
end

drainOutbox = function()
  pacerTimer = cancelTimer(pacerTimer)
  if OS.IsTestMode() then
    whisperQueue = {}
    pendingLeave = false
    state.pendingAdv = nil
    return 0
  end
  if not isEnabled() then
    whisperQueue = {}
  end
  if state.pendingAdv and state.pendingAdv.on and (not isEnabled() or not isBroadcasting()) then
    state.pendingAdv = nil
  end
  if #whisperQueue == 0 and not state.pendingAdv then
    if pendingLeave then
      pendingLeave = false
      leaveChannelIfOwned()
    end
    return 0
  end
  if OS.IsRestricted() then
    schedulePacer(1)
    return 0
  end

  local now = OS.Now()
  local maxPerMin, minGap = txLimits()
  pruneWindow(txTimes, 60, now)
  if #txTimes >= maxPerMin then
    schedulePacer(math.max(0.5, txTimes[1] + 60 - now))
    return 0
  end
  if now - lastTxAt < minGap then
    schedulePacer(minGap - (now - lastTxAt))
    return 0
  end

  -- Prioritize interactive whispers (req/ok) ahead of channel shift adverts.
  local isWhisper = #whisperQueue > 0
  local item
  if isWhisper then
    item = table.remove(whisperQueue, 1)
  else
    item = state.pendingAdv
    state.pendingAdv = nil
  end

  local dist = isWhisper and "WHISPER" or "CHANNEL"
  local target = isWhisper and item.t or getChannelId()
  if not isWhisper and target <= 0 then
    pendingLeave = false
    return 0
  end

  local ok, err = sendRaw(item.m, dist, target, now)
  if ok then
    if not isWhisper and item.on then
      state.listed = true
      state.lastAdvMsg = item.m
      state.lastAdvAt = now
      state.lastOwnOnMsg = item.m
      state.lastOwnOnSentAt = now
      state.pendingOwnEchoes = 1
    end
    if #whisperQueue > 0 or state.pendingAdv then
      schedulePacer(minGap)
    elseif pendingLeave and (isWhisper or not item.on) then
      pendingLeave = false
      leaveChannelIfOwned()
    end
    return 1
  elseif err == "throttle" then
    lastTxAt = now + 2
    if item.tr < 2 then
      item.tr = item.tr + 1
      if isWhisper then
        table.insert(whisperQueue, 1, item)
      elseif not state.pendingAdv then
        state.pendingAdv = item
      end
    end
    if #whisperQueue > 0 or state.pendingAdv then
      schedulePacer(2 + minGap)
    elseif pendingLeave then
      pendingLeave = false
      leaveChannelIfOwned()
    end
  elseif err == "restricted" then
    if isWhisper then
      table.insert(whisperQueue, 1, item)
    elseif not state.pendingAdv then
      state.pendingAdv = item
    end
    schedulePacer(1)
  elseif isWhisper and (#whisperQueue > 0 or state.pendingAdv) then
    schedulePacer(0.05)
  elseif not isWhisper and not item.on and pendingLeave then
    pendingLeave = false
    leaveChannelIfOwned()
  end
  return 0
end

local function sendOffOnce(sync, leaveAfter)
  state.advTimer = cancelTimer(state.advTimer)
  local hasPendingOff = state.pendingAdv ~= nil and not state.pendingAdv.on
  if not state.listed then
    if not hasPendingOff then
      state.pendingAdv = nil
    end
    if leaveAfter then
      if hasPendingOff and not sync then
        if not isTsuLoaded() then
          pendingLeave = true
        end
        local _, minGap = txLimits()
        schedulePacer(minGap)
      else
        pendingLeave = false
        leaveChannelIfOwned()
      end
    end
    return false, "not_listed"
  end

  local now = OS.Now()
  state.listed = false
  state.lastAdvAt = now
  state.lastAdvMsg = nil
  state.pendingAdv = nil
  if OS.IsTestMode() then
    pendingLeave = false
    return true, "test_mode"
  end
  local chanId = getChannelId()
  if chanId <= 0 then
    pendingLeave = false
    return false, "no_channel"
  end
  if sync then
    local maxPerMin = txLimits()
    pruneWindow(txTimes, 60, now)
    local restricted = OS.IsRestricted()
    if restricted or #txTimes >= maxPerMin then
      return false, restricted and "restricted" or "tx_cap"
    end
    local ok, err = sendRaw("1~S~off", "CHANNEL", chanId, now)
    return ok, ok and 1 or err
  end
  state.pendingAdv = { m = "1~S~off", on = false, tr = 0 }
  if leaveAfter and not isTsuLoaded() then
    pendingLeave = true
  end
  return true, drainOutbox()
end

checkFactionReset = function()
  local faction = OS.PlayerFaction()
  if lastFaction ~= faction then
    local hadFaction = lastFaction ~= ""
    lastFaction = faction
    if hadFaction then
      state.listed = false
      state.lastOwnOnSentAt = -999
      state.pendingOwnEchoes = 0
      whisperQueue = {}
      pendingLeave = false
      state.tsuConflict = false
      probeQueue = {}
      state.advTimer = cancelTimer(state.advTimer)
      pacerTimer = cancelTimer(pacerTimer)
      probeTimer = cancelTimer(probeTimer)
      state.lastAdvMsg = nil
      state.lastOwnOnMsg = nil
      state.pendingAdv = nil
      state.pendingReq = resetMap(state.pendingReq)
      state.seenDrivers = resetMap(state.seenDrivers)
      state.suppressOn = resetMap(state.suppressOn)
      state.probedDrivers = resetMap(state.probedDrivers)
      resetReachProofs()
      local clearFn = host and host.ClearAdapterSightings
      if type(clearFn) == "function" then
        clearFn(adapter.id)
      end
    end
  end
end

function adapter.ClearPending()
  whisperQueue = {}
  pendingLeave = false
  probeQueue = {}
  pacerTimer = cancelTimer(pacerTimer)
  state.advTimer = cancelTimer(state.advTimer)
  probeTimer = cancelTimer(probeTimer)
  state.pendingAdv = nil
  clearRetryTimers()
end

-- ==== Adapter Lifecycle & Outbound API ====

function adapter:Init(h)
  host = h
  OS.RegisterPrefix("SUMUNION")
end

function adapter:SetEnabled(on)
  if on then
    OS.RegisterPrefix("SUMUNION")
    OS.CancelPendingLeave("SummonersUnion")
    pendingLeave = false
    state.tsuConflict = false
    if state.pendingAdv and not state.pendingAdv.on then
      state.pendingAdv = nil
    end
    clearRefusal()
    ensureChannelJoined()
    if isBroadcasting() and getChannelId() > 0 then
      syncShift()
    end
  else
    clearRetryTimers()
    whisperQueue = {}
    state.tsuConflict = false
    probeQueue = {}
    probeTimer = cancelTimer(probeTimer)
    state.seenDrivers = resetMap(state.seenDrivers)
    state.suppressOn = resetMap(state.suppressOn)
    state.probedDrivers = resetMap(state.probedDrivers)
    resetReachProofs()
    sendOffOnce(false, true)
  end
end

local function scheduleAdv(delay)
  if not state.advTimer then
    state.advTimer = OS.After(math.max(0.1, delay), function()
      state.advTimer = nil
      syncShift()
    end)
  end
end

function adapter:BroadcastShift(shift)
  if not isEnabled() then
    return false, "disabled"
  end
  if OS.IsTestMode() then
    return true, "test_mode"
  end
  checkFactionReset()
  if state.tsuConflict then
    return false, "tsu_conflict"
  end
  if not isTable(shift) then
    return false, "invalid"
  end
  if shift.warlockOpen == false then
    state.advTimer = cancelTimer(state.advTimer)
    if state.pendingAdv and state.pendingAdv.on then
      state.pendingAdv = nil
    end
    if state.listed then
      sendOffOnce(false, false)
    end
    return false, "warlock_disabled"
  end

  local rawPrice, faction, pClass, pLevel = shift.price, OS.PlayerFaction(), OS.PlayerClassAndLevel()
  local price = not OS.IsSecret(rawPrice)
    and (type(rawPrice) == "number" or (type(rawPrice) == "string" and rawPrice:find("^%d+$")))
    and OS.OptNum(rawPrice)
    or nil
  local shiftState = OS.Str(shift.state, ""):lower()
  local seats = OS.OptNum(shift.seats)

  local reason = (faction ~= "A" and faction ~= "H" and "no_faction")
    or ((pClass ~= "WARLOCK" or pLevel < 20 or pLevel > 100) and "ineligible")
    or ((not price or price ~= math.floor(price) or price < 0 or price > 9999e4) and "price_out_of_range")
    or (shiftState ~= "open" and "not_open")
    or (seats ~= nil and math.floor(seats) <= 0 and "full")
    or ((OS.InCombat() or OS.IsRestricted() or OS.PlayerIsAFK() or OS.PlayerInInstance() or safeCall(IsInRaid)) and "paused")

  local dest = not reason and cleanField(shift.dest, 48) or ""
  if not reason and dest == "" then
    dest = cleanField(safeCall(GetRealZoneText), 48)
  end
  if not reason and dest == "" then
    reason = "no_zone"
  end

  local now = OS.Now()
  if reason then
    state.advTimer = cancelTimer(state.advTimer)
    if state.pendingAdv and state.pendingAdv.on then
      state.pendingAdv = nil
    end
    if not state.listed then
      return false, reason
    end
    if shiftState ~= "offline" and OS.IsRestricted() then
      return false, reason
    end
    if shiftState == "offline" or now - state.lastAdvAt >= 30 then
      sendOffOnce(false, false)
    else
      scheduleAdv(30 - now + state.lastAdvAt)
    end
    return false, reason
  end

  local chanId, joinErr = ensureChannelJoined()
  if chanId <= 0 then
    return false, joinErr or "no_channel"
  end

  local wireMsg = "1~S~on~" .. price .. "~" .. pLevel .. "~" .. dest .. "~" .. cleanField(shift.note, 40)
  if state.listed and wireMsg == state.lastAdvMsg and now - state.lastAdvAt < 300 then
    state.advTimer = cancelTimer(state.advTimer)
    return true, 0
  end
  if not state.listed and state.pendingAdv and state.pendingAdv.on and state.pendingAdv.m == wireMsg then
    return true, 0
  end
  if now - state.lastAdvAt < 30 then
    scheduleAdv(30 - now + state.lastAdvAt)
    return true, 0
  end

  state.advTimer = cancelTimer(state.advTimer)
  state.pendingAdv = { m = wireMsg, on = true, tr = 0 }
  return true, drainOutbox()
end

syncShift = function()
  local driver = OS.Driver
  if not OS.IsTestMode() and isEnabled() and isBroadcasting() and driver and type(driver.GetShift) == "function" then
    local shift = driver.GetShift()
    if isTable(shift) and (shift.warlockOpen ~= false or state.listed or (state.pendingAdv and state.pendingAdv.on)) then
      adapter:BroadcastShift(shift)
    end
  end
end

function adapter:CloseShift()
  for idx = #whisperQueue, 1, -1 do
    local item = whisperQueue[idx]
    if item.k:sub(1, 3) == "ok:" then
      if item.rid and item.rid ~= "" then
        okByReqId[item.rid] = nil
      end
      okByRider[item.k:sub(4)] = nil
      table.remove(whisperQueue, idx)
    end
  end
  return sendOffOnce(false, false)
end

function adapter:BroadcastBounty()
  return false, "unsupported"
end

-- Passive discovery only: joins the shared channel if needed and emits zero wire queries.
function adapter:Ping()
  if OS.IsTestMode() then
    return false, "test_mode"
  end
  if not isEnabled() then
    return false, "disabled"
  end
  if not needsManualJoin and not OS.IsRestricted() then
    ensureChannelJoined()
  end
  return false, "passive"
end

function adapter:SendRequest(target, req)
  if not isEnabled() then
    return false, "disabled"
  end
  if OS.IsTestMode() then
    return true, "test_mode"
  end
  if not isTable(req) then
    return false, "invalid"
  end
  if req.isQuickRide then
    return false, "no_quickride"
  end
  local faction = OS.PlayerFaction()
  if faction ~= "A" and faction ~= "H" then
    return false, "no_faction"
  end
  local targetName, driverKey = normTarget(target)
  if targetName == "" or driverKey == "" then
    return false, "target"
  end
  if OS.IsSelf(target) then
    return false, "self"
  end

  local now = OS.Now()
  local cooldown = reqCooldowns[driverKey]
  if cooldown and now >= cooldown.ts and now - cooldown.ts < 120 then
    local isDedup = req.id ~= nil and cooldown.id == req.id
    return isDedup, isDedup and "dedup_resend" or "cooldown"
  end
  pruneWindow(reqTimes, 600, now)
  if #reqTimes >= 5 then
    return false, "rate_limit"
  end

  -- Guard req.fromZone against WoW secret strings before type/string operations (SU-P2-01).
  local fromZone = req.fromZone
  fromZone = (not OS.IsSecret(fromZone) and type(fromZone) == "string" and fromZone ~= "")
    and fromZone
    or safeCall(GetRealZoneText)
  if not enqueueWhisper("req:" .. driverKey, "1~S~req~" .. cleanField(fromZone, 48), targetName) then
    return false, "queue_full"
  end

  putTimed(reqCooldowns, driverKey, { id = req.id, ts = now }, 120, now)
  putTimed(state.pendingReq, driverKey, { id = req.id, price = OS.OptNum(req.price), ts = now }, 600, now)
  putTimed(state.probedDrivers, driverKey, now, 1800, now)
  reqTimes[#reqTimes + 1] = now
  return true, drainOutbox()
end

function adapter:SendAccept(target, reqId)
  if not isEnabled() then
    return false, "disabled"
  end
  if OS.IsTestMode() then
    return true, "test_mode"
  end
  if state.tsuConflict then
    return false, "tsu_conflict"
  end
  local targetName, riderKey = normTarget(target)
  if targetName == "" or riderKey == "" then
    return false, "target"
  end

  local now = OS.Now()
  local idStr = OS.Str(reqId, "")
  if (idStr ~= "" and okByReqId[idStr] and now >= okByReqId[idStr] and now - okByReqId[idStr] < 300)
    or (okByRider[riderKey] and now >= okByRider[riderKey] and now - okByRider[riderKey] < 5)
  then
    return true, "dedup_ok"
  end
  if not enqueueWhisper("ok:" .. riderKey, "1~S~ok", targetName, idStr) then
    return false, "queue_full"
  end
  if idStr ~= "" then
    putTimed(okByReqId, idStr, now, 300, now)
  end
  putTimed(okByRider, riderKey, now, 60, now)
  return true, drainOutbox()
end

local function noop()
  return true, "noop"
end

adapter.SendDecline = noop
adapter.SendCancel = noop
adapter.SendQueuePos = noop
adapter.SendStage = noop
adapter.SendLanded = noop
adapter.SendSummonAccepted = noop

function adapter:Stats()
  return {
    rx = state.stats.rx,
    tx = state.stats.tx,
    dropped = state.stats.dropped,
    seen = host and host.GetSightingCount(adapter.id) or 0,
    channel = "SummonersUnion",
  }
end

function adapter.ReachFacts()
  local enabled = isEnabled()
  local isRefused, reason = refusalState()
  local joined = enabled and getChannelId() > 0
  return {
    enabled = enabled,
    channel = "SummonersUnion",
    joined = joined,
    needsManualJoin = enabled and needsManualJoin and not joined,
    refusedReason = enabled and isRefused and reason or nil,
    refusedUntil = enabled and isRefused and refusedUntil or 0,
    channelCapHit = enabled and channelCapHit,
    loginDeferred = enabled and loginDeferred,
    loginSettled = loginSettled,
    tsuLoaded = isTsuLoaded(),
    tsuConflict = enabled and state.tsuConflict,
    lastOwnEchoAt = lastOwnEchoAt,
    lastOtherHeardAt = lastOtherHeardAt,
  }
end

-- ==== Rate Limiters, Reach Proofs & Cross-Ruleset Probes ====

local function recordHeard(isOwn, now)
  local prev = isOwn and lastOwnEchoAt or lastOtherHeardAt
  local stale = prev <= 0 or now - prev > (isOwn and 600 or 300)
  if stale or now - prev >= 10 then
    if isOwn then
      lastOwnEchoAt = now
    else
      lastOtherHeardAt = now
    end
  end
  if stale then
    emitNetworksChanged()
  end
end

-- Mutes a flooding sender for 300s after >60 summon packets in 60s.
local function checkRawRate(senderKey, now)
  local entry = rawHits[senderKey]
  if entry then
    if entry.mu > 0 then
      if now < entry.mu then
        return true
      end
      entry.mu, entry.st, entry.n, entry.ts = 0, now, 1, now
      return false
    end
    if now < entry.st or now - entry.st >= 60 then
      entry.st, entry.n, entry.ts = now, 1, now
    else
      entry.n, entry.ts = entry.n + 1, now
      if entry.n > 60 then
        entry.mu = now + 300
        return true
      end
    end
    return false
  end
  putTimed(rawHits, senderKey, { st = now, n = 1, mu = 0, ts = now }, 300, now)
  return false
end

-- Enforces >=5s between same-kind channel adverts and <= 4 adverts/60s per sender (rejects the 5th).
local function checkAdRate(senderKey, isOn, now)
  local entry = advLimits[senderKey]
  if not entry then
    putTimed(advLimits, senderKey, { w = { now }, on = isOn and now or -999, off = isOn and -999 or now, ts = now }, 60, now)
    return true
  end
  local lastSame = isOn and entry.on or entry.off
  if lastSame > -900 and now >= lastSame and now - lastSame < 5 then
    return false
  end
  pruneWindow(entry.w, 60, now)
  if #entry.w >= 4 then
    return false
  end
  entry.w[#entry.w + 1] = now
  entry.ts = now
  if isOn then
    entry.on = now
  else
    entry.off = now
  end
  return true
end

-- Sends silent OPENSUM probes to verify cross-ruleset reachability without counting toward SUMUNION stats.tx.
local function drainProbe()
  probeTimer = nil
  if not isEnabled() or OS.IsTestMode() or OS.IsRestricted() then
    return
  end
  local now = OS.Now()
  while #probeQueue > 0 do
    local entry = table.remove(probeQueue, 1)
    local driverKey, targetName = entry[1], entry[2]
    if isActiveEntry(state.seenDrivers, driverKey, now, 720)
      and not state.pendingReq[driverKey]
      and not isActiveEntry(state.probedDrivers, driverKey, now)
      and not OS.IsOtherRuleset(targetName)
    then
      putTimed(state.probedDrivers, driverKey, now, 1800, now)
      OS.SendAddonMsg("OPENSUM", "T~1~aaaaaa", "WHISPER", targetName)
      probeTimer = #probeQueue > 0 and OS.After(2, drainProbe) or nil
      return
    end
  end
end

local function enqueueProbe(driverKey, rawSender, now)
  if OS.IsTestMode()
    or OS.IsRestricted()
    or (OS.PlayerRealm() ~= "" and OS.DetectRuleset() == "")
    or isActiveEntry(state.probedDrivers, driverKey, now)
    or #probeQueue >= 20
  then
    return
  end
  for idx = 1, #probeQueue do
    if probeQueue[idx][1] == driverKey then
      return
    end
  end
  local targetName = normTarget(rawSender)
  if targetName ~= "" then
    probeQueue[#probeQueue + 1] = { driverKey, targetName }
    probeTimer = probeTimer or OS.After(1, drainProbe)
  end
end

local function onDriverMiss(driverName)
  local key = canonKey(driverName)
  if key == "" then
    return
  end
  local seenAt = state.seenDrivers[key]
  local now = OS.Now()
  state.seenDrivers[key] = nil
  state.pendingReq[key] = nil
  reqCooldowns[key] = nil
  host.RemoveDriver(adapter.id, driverName)
  if seenAt or isActiveEntry(state.probedDrivers, key, now) then
    putTimed(state.suppressOn, key, now, 1800, now)
    if seenAt and now >= seenAt and now - seenAt <= 720 then
      OS.NoteOtherRuleset(driverName)
    end
  end
end

-- ==== Inbound SUMUNION Message Dispatcher ====

function adapter.HandleMessage(msg, dist, sender, chanName)
  if OS.IsTestMode() or not isEnabled() then
    return
  end
  local adapterId = adapter.id
  local noteChanAct = OS.NoteChanAct
  if OS.IsSecret(msg) or OS.IsSecret(dist) or OS.IsSecret(sender) or type(msg) ~= "string" then
    return recordDrop()
  end
  if #msg == 0 or #msg > 255 then
    if #msg > 0 then
      recordDrop()
    end
    return
  end
  local faction = OS.PlayerFaction()
  if faction ~= "A" and faction ~= "H" then
    return recordDrop()
  end
  checkFactionReset()

  local fullSender = OS.FullName(sender)
  local cleanSender = OS.CleanName(fullSender)
  if cleanSender == "" then
    return recordDrop()
  end
  if dist ~= "CHANNEL" and dist ~= "WHISPER" then
    dist = OS.Str(dist, ""):upper()
  end
  local isChannel = dist == "CHANNEL"
  -- Check OS.IsSecret(chanName) strictly before boolean/string tests so WoW secret values cannot throw (SU-P1-01).
  if isChannel and (OS.IsSecret(chanName) or not chanName or normChannelName(chanName) ~= "summonersunion") then
    return recordDrop()
  end

  local now = OS.Now()

  -- Self-echo tracking and coexistence yield when the standalone addon broadcasts on our own character.
  if OS.IsSelf(fullSender) then
    if isChannel then
      recordHeard(true, now)
    end
    if isTsuLoaded() then
      if msg:sub(1, 7) == "1~S~on~" then
        if isChannel and state.lastOwnOnMsg == msg and state.pendingOwnEchoes > 0
          and now >= state.lastOwnOnSentAt and now - state.lastOwnOnSentAt <= 10
        then
          state.pendingOwnEchoes = state.pendingOwnEchoes - 1
        else
          state.listed = false
          state.lastAdvMsg = nil
          state.advTimer = cancelTimer(state.advTimer)
          if state.pendingAdv and state.pendingAdv.on then
            state.pendingAdv = nil
          end
          if not state.tsuConflict then
            state.tsuConflict = true
            emitNetworksChanged()
          end
        end
      elseif msg == "1~S~off" then
        if state.tsuConflict and not state.listed then
          state.tsuConflict = false
          if isChannel then
            syncShift()
          else
            scheduleAdv(4)
          end
          emitNetworksChanged()
        elseif isChannel and state.listed then
          state.listed = false
          state.lastAdvMsg = nil
          scheduleAdv(math.max(1, 30 - now + state.lastAdvAt))
        end
      end
    end
    return
  end

  -- Silently ignore non-summon wire kinds before raw rate limiting so external bursts never false-mute peers.
  if msg:sub(1, 4) ~= "1~S~" then
    return
  end
  if not isChannel and dist ~= "WHISPER" then
    return
  end

  local senderKey = canonKey(fullSender)
  if senderKey == "" then
    return recordDrop()
  end

  -- Dual-role blocklist: still allow channel 1~S~off to clear an existing listing, then filter by role.
  local blockedAny = isBlocked(fullSender, "any")
  if blockedAny then
    if isChannel and msg == "1~S~off" then
      state.seenDrivers[senderKey] = nil
      host.RemoveDriver(adapterId, cleanSender)
      return
    end
    local blockedDriver = isBlocked(fullSender, "driver")
    local blockedRider = isBlocked(fullSender, "rider")
    if (blockedDriver and blockedRider)
      or (blockedRider and dist == "WHISPER" and (msg == "1~S~req" or msg:sub(1, 8) == "1~S~req~"))
      or (blockedDriver and (msg == "1~S~ok" or msg:sub(1, 7) == "1~S~on~"))
    then
      return recordDrop()
    end
  end

  if checkRawRate(senderKey, now) then
    return recordDrop()
  end

  -- Inbound 1~S~on~ (channel shift advert)
  if msg:sub(1, 7) == "1~S~on~" then
    if not isChannel then
      return recordDrop()
    end
    local priceStr, levelStr, destStr, noteStr = msg:match("^1~S~on~(%d+)~(%d+)~([^~]*)~?([^~]*)")
    if not priceStr or #priceStr > 8 or #levelStr < 2 or #levelStr > 3 then
      return recordDrop()
    end
    local price = OS.OptNum(priceStr)
    local lvl = OS.OptNum(levelStr)
    if price > 9999e4 or lvl < 20 or lvl > 100 then
      return recordDrop()
    end
    local dest = cleanField(destStr, 48)
    if dest == "" then
      return recordDrop()
    end
    if not blockedAny then
      recordHeard(false, now)
    end
    if OS.IsOtherRuleset(fullSender) or isActiveEntry(state.suppressOn, senderKey, now) then
      return
    end
    if not checkAdRate(senderKey, true, now) then
      return recordDrop()
    end
    state.stats.rx = state.stats.rx + 1
    putTimed(state.seenDrivers, senderKey, now, 720, now)
    if noteChanAct then
      noteChanAct(adapterId, "SummonersUnion", "d", senderKey)
    end
    if host.ReportDriver(adapterId, {
      name = cleanSender,
      rawName = fullSender,
      dest = dest,
      destWire = dest,
      mapID = 0,
      x = 0,
      y = 0,
      price = price,
      state = "open",
      queue = 0,
      faction = faction,
      note = cleanField(noteStr, 40),
      quickRide = false,
      driverClass = "WARLOCK",
      driverLevel = lvl,
      readOnly = false,
    }) then
      enqueueProbe(senderKey, fullSender, now)
    end

  -- Inbound 1~S~off (channel shift close)
  elseif msg == "1~S~off" then
    if not isChannel then
      return recordDrop()
    end
    recordHeard(false, now)
    if not checkAdRate(senderKey, false, now) then
      return recordDrop()
    end
    state.stats.rx = state.stats.rx + 1
    state.seenDrivers[senderKey] = nil
    host.RemoveDriver(adapterId, cleanSender)

  -- Inbound WHISPER (1~S~ok accept / 1~S~req~ request)
  elseif dist == "WHISPER" and (msg == "1~S~ok" or msg == "1~S~req" or msg:sub(1, 8) == "1~S~req~") then
    state.suppressOn[senderKey] = nil
    putTimed(state.probedDrivers, senderKey, now, 1800, now)
    OS.ClearOtherRuleset(fullSender)

    if msg == "1~S~ok" then
      local active = OS.Rider and OS.Rider.active
      if not isTable(active)
        or active.adapterId ~= adapterId
        or active.status ~= "requested"
        or active.isQuickRide
        or canonKey(active.rawDriver or active.driver or active.driverKey) ~= senderKey
      then
        return recordDrop()
      end
      local pending = state.pendingReq[senderKey]
      state.pendingReq[senderKey] = nil
      local fromName = OS.Key(cleanSender) == active.driverKey and cleanSender or active.driver or cleanSender
      state.stats.rx = state.stats.rx + 1
      local matched = pending and pending.id == active.id
      host.OnRideEvent(adapterId, {
        kind = "A",
        id = matched and pending.id or nil,
        from = fromName,
        price = matched and pending.price or nil,
        eta = 0,
      })
    else
      local driver = OS.Driver
      local reqZone = msg:match("^1~S~req~([^~]*)")
      if state.tsuConflict or not isBroadcasting() or driver.state ~= "open" then
        return recordDrop()
      end
      local pClass, pLevel = OS.PlayerClassAndLevel()
      local getShift = driver.GetShift
      local shift = type(getShift) == "function" and getShift() or nil
      if isTable(shift) and shift.warlockOpen == false then
        return recordDrop()
      end
      local price = OS.OptNum(isTable(shift) and shift.price or nil)
      if pClass ~= "WARLOCK" or pLevel < 20 or pLevel > 100 or not price or price ~= math.floor(price) or price < 0 or price > 9999e4 then
        return recordDrop()
      end
      local inQueue = false
      local queue = driver.queue
      if isTable(queue) then
        for idx = 1, #queue do
          local entry = queue[idx]
          if entry and canonKey(entry.rawRider or entry.rider or entry.key) == senderKey then
            inQueue = true
            break
          end
        end
      end
      if state.reqByRider[senderKey] and now >= state.reqByRider[senderKey] and now - state.reqByRider[senderKey] < (inQueue and 120 or 30) then
        return recordDrop()
      end
      pruneWindow(state.globalReqs, 300, now)
      if #state.globalReqs >= 6 then
        return recordDrop()
      end
      putTimed(state.reqByRider, senderKey, now, 300, now)
      state.globalReqs[#state.globalReqs + 1] = now
      state.stats.rx = state.stats.rx + 1
      if noteChanAct then
        noteChanAct(adapterId, "SummonersUnion", "r", senderKey)
      end
      host.OnIncomingRequest(adapterId, {
        id = OS.NewId(),
        rider = cleanSender,
        rawRider = fullSender,
        dest = "",
        price = price,
        note = cleanField(reqZone, 48),
        isQuickRide = false,
      })
    end
  else
    return recordDrop()
  end
end

-- ==== WoW Events, Bus Hooks & Adapter Registration ====

OS.RegisterEvent("CHAT_MSG_ADDON", function(_, pfx, msg, dist, sender, _, _, lid, ch)
  if not OS.IsTestMode() and OS.Str(pfx, "") == "SUMUNION" then
    adapter.HandleMessage(msg, dist, sender, OS.ResolveAddonChan(lid, ch))
  end
end)

local function tryResumeChannel()
  if OS.IsTestMode() or not isEnabled() or needsManualJoin then
    return false
  end
  if loginDeferred then
    if areServerChannelsReady() and not retrySettleTimer then
      retrySettleTimer = OS.After(2, function()
        retrySettleTimer = nil
        onLoginSettle()
      end)
    end
    return false
  end
  if retryJoin and ensureChannelJoined() > 0 then
    emitNetworksChanged()
    return true
  end
  return false
end

OS.RegisterEvent("CHANNEL_PASSWORD_REQUEST", function(_, ch)
  if not OS.IsTestMode() and isEnabled() and normChannelName(ch) == "summonersunion" then
    OS.HidePwd()
    refusedReason = "CHANNEL_PASSWORD_REQUEST"
    refusedUntil = OS.Now() + 600
    emitNetworksChanged()
  end
end)

OS.RegisterEvent("CHAT_MSG_CHANNEL_NOTICE", function(_, notice, _, _, chFull, _, _, _, _, chBase)
  if OS.IsTestMode() or not isEnabled() then
    return
  end
  local kind = OS.Str(notice, ""):upper()
  local refusalTtl = REFUSAL_TTLS[kind]
  if not refusalTtl and kind ~= "YOU_JOINED" and kind ~= "YOU_CHANGED" and kind ~= "YOU_LEFT" then
    return
  end
  local chNorm = normChannelName(OS.Str(chBase, "") ~= "" and chBase or chFull)
  if kind == "YOU_LEFT" and chNorm ~= "summonersunion" and channelCapHit and not needsManualJoin then
    clearRefusal()
    retryJoin = true
    if not tryResumeChannel() then
      emitNetworksChanged()
    end
  end
  if (kind == "YOU_JOINED" or kind == "YOU_CHANGED") and (loginDeferred or retryJoin) and chNorm ~= "summonersunion" then
    tryResumeChannel()
  end
  if chNorm ~= "summonersunion" then
    return
  end
  if refusalTtl then
    if kind == "WRONG_PASSWORD" or kind == "CHANNEL_PASSWORD_REQUEST" then
      OS.HidePwd()
    end
    if kind == "CHANNEL_FULL" and OS.GetChannelSlotStats().full then
      markChannelCap(true)
      return
    end
    refusedReason = kind
    refusedUntil = OS.Now() + refusalTtl
    if kind == "THROTTLED" then
      retryJoin = true
    end
    emitNetworksChanged()
    return
  end
  if kind == "YOU_JOINED" or kind == "YOU_CHANGED" then
    clearRetryTimers()
    clearRefusal()
    loginSettled = true
    hideChannel()
    if kind == "YOU_JOINED" then
      syncShift()
    end
    emitNetworksChanged()
  else
    local ownLeave = OS.WasRecentOwnLeave("SummonersUnion", 2)
    if not ownLeave then
      clearRetryTimers()
      needsManualJoin = true
    end
    if not ownLeave or getChannelId() <= 0 then
      state.listed = false
      state.advTimer = cancelTimer(state.advTimer)
      state.lastAdvMsg = nil
      if state.pendingAdv and state.pendingAdv.on then
        state.pendingAdv = nil
      end
      resetReachProofs()
      if ownLeave then
        ensureChannelJoined()
      end
    end
    emitNetworksChanged()
  end
end)

OS.RegisterEvent("CHANNEL_UI_UPDATE", function()
  if OS.IsTestMode() or not isEnabled() then
    return
  end
  if getChannelId() > 0 then
    if loginDeferred or retryJoin or needsManualJoin or refusedReason or channelCapHit then
      clearRetryTimers()
      clearRefusal()
      loginSettled = true
      hideChannel()
      syncShift()
      emitNetworksChanged()
    end
  elseif state.listed or lastOwnEchoAt > 0 or lastOtherHeardAt > 0 then
    emitNetworksChanged()
  end
end)

OS.RegisterEvent("CHAT_MSG_SYSTEM", function(_, msg)
  if OS.IsTestMode() or not isEnabled() or OS.IsSecret(msg) then
    return
  end
  local text = OS.Str(msg, "")
  if text == "" then
    return
  end
  if OS.IsChannelCapMessage(text) and not needsManualJoin and getChannelId() <= 0 then
    markChannelCap(true)
    return
  end
  local missing = OS.MatchPlayerNotFound(text)
  if missing and host then
    onDriverMiss(missing)
  end
end)

OS.On("DRIVER_UNREACHABLE", function(driverName)
  if isEnabled() and host then
    onDriverMiss(driverName)
  end
end)

local function onRecovery()
  if not OS.IsTestMode() and not OS.IsRestricted() then
    tryResumeChannel()
    syncShift()
    drainOutbox()
    if #probeQueue > 0 and not probeTimer then
      probeTimer = OS.After(1, drainProbe)
    end
  end
end

local function onZoneOrWorld()
  checkFactionReset()
  tryResumeChannel()
  syncShift()
end

OS.RegisterEvent("PLAYER_REGEN_ENABLED", onRecovery)
OS.RegisterEvent("ADDON_RESTRICTION_STATE_CHANGED", onRecovery)
OS.RegisterEvent("ZONE_CHANGED_NEW_AREA", onZoneOrWorld)
OS.RegisterEvent("PLAYER_ENTERING_WORLD", onZoneOrWorld)
OS.RegisterEvent("GROUP_ROSTER_UPDATE", syncShift)
OS.RegisterEvent("PLAYER_REGEN_DISABLED", syncShift)
OS.RegisterEvent("PLAYER_LEVEL_UP", syncShift)

OS.RegisterEvent("PLAYER_FLAGS_CHANGED", function(_, unit)
  if unit == nil or (not OS.IsSecret(unit) and unit == "player") then
    syncShift()
  end
end)

OS.RegisterEvent("PLAYER_LOGIN", function()
  if not OS.IsTestMode() and isEnabled() then
    ensureChannelJoined()
  end
end)

OS.RegisterEvent("PLAYER_LOGOUT", function()
  if OS.IsTestMode() then
    return
  end
  if state.listed then
    sendOffOnce(true, false)
  elseif state.pendingAdv and not state.pendingAdv.on then
    pendingLeave = false
    pacerTimer = cancelTimer(pacerTimer)
    state.pendingAdv = nil
    local chanId = getChannelId()
    local now = OS.Now()
    local maxPerMin = txLimits()
    if chanId > 0 and not OS.IsRestricted() then
      pruneWindow(txTimes, 60, now)
      if #txTimes < maxPerMin then
        sendRaw("1~S~off", "CHANNEL", chanId, now)
      end
    end
  end
end)

OS.On("TESTMODE_CHANGED", function()
  if OS.IsTestMode() then
    adapter.ClearPending()
  end
end)

OS.Every(30, function()
  if not OS.IsTestMode() and isEnabled() and state.listed and isBroadcasting() and OS.Now() - state.lastAdvAt >= 300 then
    syncShift()
  end
end)

OS.AdapterHost.Register(adapter)
