local _, OS = ...

-- ==== Helper Aliases & Module Identity ====
-- Keep hot stdlib and multi-use OS.* locals for Lua 5.1 speed and release-size budget;
-- avoid pooling booleans/strings or 1-use helpers so every proto stays well under uv51 <= 45.

local FLOOR, MAX, MIN, TYPE, PAIRS = math.floor, math.max, math.min, type, pairs
local Str, Num, OptNum, Sanitize = OS.Str, OS.Num, OS.OptNum, OS.Sanitize
local Key, CleanName, IsSecret, Now = OS.Key, OS.CleanName, OS.IsSecret, OS.Now
local PlayerFaction, After, IsTestMode = OS.PlayerFaction, OS.After, OS.IsTestMode
local ScanChanList, HideAddonChannel, LeaveChan = OS.ScanChanList, OS.HideAddonChannel, OS.LeaveChan
local GetChannelSlotStats, CancelPendingLeave = OS.GetChannelSlotStats, OS.CancelPendingLeave
local IsChanBlocked, GetChannelIdByName = OS.IsChanBlocked, OS.GetChannelIdByName

local stats = { rx = 0, tx = 0, dropped = 0 }
local adapter = {
  id = "native",
  label = "OpenSummons (OPENSUM)",
  prefix = "OPENSUM",
  enabledDefault = true,
  readOnly = false,
  stats = stats,
}
local host

local function EmitNetworksChanged()
  OS.Emit("NETWORKS_CHANGED")
end

-- ==== Constants & Adapter State ====

-- 12-word slot rotation: slot 1..12 omit round suffix; round 2+ append numeric suffix (max slot 400).
local SLOT_WORDS = {
  "", "Amber", "Azure", "Coral", "Gold", "Jade",
  "Onyx", "Opal", "Pearl", "Ruby", "Sage", "Teal",
}
local SLOT_WORD_INDEX = {}
do
  for idx = 1, #SLOT_WORDS do
    SLOT_WORD_INDEX[SLOT_WORDS[idx]:lower()] = idx
  end
end

local VALID_STATES = { open = 1, busy = 1, paused = 1, offline = 1 }

-- Channel-notice refusal cooldowns (seconds); soft notices use 10s retry backoff instead of slot skip.
local REFUSAL_TTL = {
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

local lastBroadcastAt = -15
local lastQueuePosSent = {}
local whisperPingAt = {}
local lastOwnEchoAt = 0
local lastOtherHeardAt = 0
local lastWhisperReplyAt = -999
local syncedFaction = ""
local wantJoin = false
local loginDeferred = false
local loginSettled = false
local refusedUntil = 0
local channelCapHit = false
local quietReplyTimer
local loginDeferTimer
local serverReadyTimer
local refusedReason

-- Channel walk & probe state (compact keys kept intentionally for release byte budget):
--   i=cursor slot, ch=active channel name, sl=active slot, lk=locked, mn=manual-leave flag,
--   wi=walk initialized, lc=last candidate name, ja=joined-at, lw=live-channel DB write epoch,
--   nj=next-join-allowed timestamp, sk=skipped slots (slot->until), qp=Q ping peer sets (slot->set),
--   tw=walk timer, te=echo-timeout timer, tp=join/throttle retry timer, ps=last pinged slot,
--   pr=probed slot, pq=probe Q sent, pt=probe timeout timer, pn=last slot-1 probe time,
--   pc=last look-down probe time, slL=recently freed channel timestamps for cap eviction.
local walk = { i = 1, ja = 0, lw = 0, nj = 0, sk = {}, qp = {} }

-- ==== Peer Ruleset Cache (250-Entry LRU) ====
-- Tracks peer ruleset codes (`rc`), last-seen timestamp (`at`), and same-server flag (`ss`)
-- so whisper handshakes and player-not-found notices can detect cross-ruleset traffic.

local TouchPeerRuleset
do
  local peerCache, peerCount = {}, 0

  function TouchPeerRuleset(peerKey, rulesetCode, sameServer)
    if not peerKey or peerKey == "" then
      return
    end
    if rulesetCode == nil or rulesetCode == false then
      local entry = peerCache[peerKey]
      if not entry then
        local altKey = OS.AltRealmlessKey(peerKey)
        entry = altKey and peerCache[altKey]
      end
      if rulesetCode == false and entry and entry.rc ~= "" then
        OS.LearnSelfRulesetFromPeer(entry.rc)
      end
      return entry
    end
    local now, existing = Now(), peerCache[peerKey]
    if existing then
      existing.rc, existing.at, existing.ss = rulesetCode, now, sameServer
      return
    end
    if peerCount >= 250 then
      local oldestKey, oldestAt
      for k, entry in PAIRS(peerCache) do
        if not oldestAt or entry.at < oldestAt then
          oldestKey, oldestAt = k, entry.at
        end
      end
      if oldestKey then
        peerCache[oldestKey], peerCount = nil, peerCount - 1
      end
    end
    peerCache[peerKey], peerCount = { rc = rulesetCode, at = now, ss = sameServer }, peerCount + 1
  end
end

-- ==== Slot Codec & Channel Discovery ====

local function IsEnabled()
  return host and host.IsEnabled(adapter.id) or false
end

local function IsDriverBroadcasting()
  return OS.Driver and OS.Driver.IsBroadcasting and OS.Driver.IsBroadcasting() or false
end

local function CancelTimer(timer)
  if timer then
    timer.Cancel()
  end
end

local function StripChanName(rawName)
  return (rawName ~= nil and not IsSecret(rawName))
    and (Str(rawName, ""):gsub("^%d+%.%s*", ""):match("^%s*(.-)%s*$") or ""):lower()
    or ""
end

local function RecordDrop()
  stats.dropped = stats.dropped + 1
end

local function SlotName(slot, faction)
  faction = faction or PlayerFaction()
  if TYPE(slot) ~= "number" or slot < 1 or slot > 400 or slot ~= FLOOR(slot) or (faction ~= "A" and faction ~= "H") then
    return
  end
  local round = FLOOR((slot - 1) / 12) + 1
  return "OpenSummon" .. SLOT_WORDS[(slot - 1) % 12 + 1] .. faction .. (round == 1 and "" or round)
end

local function FindSlot(chanName, faction)
  faction = faction or PlayerFaction()
  if faction ~= "A" and faction ~= "H" then
    return
  end
  local word, facChar, roundStr = StripChanName(chanName):match("^opensummon([a-z]*)([ha])(%d*)$")
  local wordIdx = word and facChar == (faction == "A" and "a" or "h") and SLOT_WORD_INDEX[word]
  local roundNum = wordIdx and (roundStr == "" and 1 or (roundStr:sub(1, 1) ~= "0" and tonumber(roundStr)))
  local slot = roundNum and (roundStr == "" or roundNum >= 2) and (roundNum - 1) * 12 + wordIdx
  return slot and slot <= 400 and slot or nil
end

adapter.SlotName, adapter.FindSlot = SlotName, FindSlot

local function FallbackChanName()
  return walk.ch or SlotName(1) or ""
end

local function IsSlotSkipped(slot)
  local skipUntil = walk.sk[slot]
  if skipUntil and Now() <= skipUntil then
    return true
  end
  walk.sk[slot] = nil
  return false
end

local FindLowestJoinedSlot
do
  local scanRespectSkip, scanBestSlot

  local function ScanJoinedSlotCb(chanId, chanName, disabled)
    if not disabled and TYPE(chanId) == "number" and chanId > 0 then
      local slot = FindSlot(chanName)
      if slot and (not scanRespectSkip or not IsSlotSkipped(slot)) and (not scanBestSlot or slot < scanBestSlot) then
        scanBestSlot = slot
      end
    end
  end

  function FindLowestJoinedSlot(respectSkip)
    scanRespectSkip, scanBestSlot = respectSkip, nil
    ScanChanList(ScanJoinedSlotCb)
    return scanBestSlot, scanBestSlot and SlotName(scanBestSlot) or nil
  end
end

-- ==== Channel Walk, Refusal & Join State Machine ====

local EnsureChannel, StartEchoTimeout, SkipSlot, JoinSlot, WalkProber

local function StopTimersAndProbe()
  walk.tw, walk.te, walk.tp = CancelTimer(walk.tw), CancelTimer(walk.te), CancelTimer(walk.tp)
  WalkProber(2, 0)
end

local function ResetWalkState()
  StopTimersAndProbe()
  walk = { i = 1, ja = 0, lw = 0, nj = 0, sk = {}, qp = {} }
end

local function ClearRefusal()
  refusedReason, refusedUntil, channelCapHit = nil, 0, false
end

adapter.ClearRefusal = ClearRefusal

function adapter.ResetReachProofs()
  if (lastOwnEchoAt > 0 and lastOwnEchoAt >= walk.ja) or (lastOtherHeardAt > 0 and lastOtherHeardAt >= walk.ja) then
    walk.te = CancelTimer(walk.te)
  end
  lastOwnEchoAt, lastOtherHeardAt = 0, 0
end

local function ClearLoginDefer()
  wantJoin, loginDeferred = false, false
  loginDeferTimer, serverReadyTimer = CancelTimer(loginDeferTimer), CancelTimer(serverReadyTimer)
end

local function CurrentRefusal()
  if channelCapHit then
    return true, refusedReason or "CHANNEL_FULL"
  end
  if refusedUntil > 0 and Now() < refusedUntil then
    return true, refusedReason or "refused"
  end
  refusedReason, refusedUntil = nil, 0
  return false
end

local function AreChannelsReady()
  return OS.AreServerChannelsReady() or FindLowestJoinedSlot(false) ~= nil
end

local function LiveChannelDbKey()
  local ruleset = OS.DetectRuleset()
  return (ruleset ~= "" and ruleset or "auto") .. "|" .. (PlayerFaction() == "A" and "A" or "H")
end

local function HandleCapHit()
  channelCapHit, refusedReason, refusedUntil = true, "CHANNEL_FULL", Now() + 600
  OS.NoteChannelCapHit()
  StopTimersAndProbe()
  walk.mn = walk.ch == nil
  EmitNetworksChanged()
end

local function FindNextUnskippedSlot()
  for _ = 1, 400 do
    if not IsSlotSkipped(walk.i) then
      return walk.i
    end
    walk.i = walk.i % 400 + 1
  end
  walk.mn = walk.ch == nil
  EmitNetworksChanged()
end

local function OnWalkTimer()
  walk.tw = nil
  if not IsTestMode() and IsEnabled() and not walk.lk and not channelCapHit then
    EnsureChannel()
  end
end

local function ScheduleWalk()
  if channelCapHit or loginDeferred or PlayerFaction() == "" or IsTestMode() or not FindNextUnskippedSlot() then
    return false
  end
  walk.tw = CancelTimer(walk.tw)
  local delay = MAX(0, walk.nj - Now())
  if delay == 0 then
    delay = 4
    walk.nj = Now() + 4
  end
  walk.tw = After(delay, OnWalkTimer)
  return true
end

SkipSlot = function(slot, shouldLeave, longSkip)
  walk.te, walk.tp, walk.ps = CancelTimer(walk.te), CancelTimer(walk.tp), nil
  if IsTestMode() then
    walk.tw = CancelTimer(walk.tw)
    return
  end
  local now, droppedActive = Now(), false
  if slot then
    walk.sk[slot], walk.qp[slot] = now + (longSkip and 1800 or 180), nil
    if walk.sl == slot then
      walk.ch, walk.sl, walk.lk, droppedActive = nil, nil, false, true
      adapter.ResetReachProofs()
    end
    if shouldLeave then
      local chanName = SlotName(slot)
      if chanName then
        LeaveChan(chanName)
      end
    end
  end
  walk.i = ((slot or walk.i) % 400) + 1
  walk.nj = MAX(walk.nj, now + 4)
  if ScheduleWalk() and droppedActive then
    EmitNetworksChanged()
  end
end

StartEchoTimeout = function(slot)
  if walk.lk or IsTestMode() then
    return
  end
  walk.te = CancelTimer(walk.te)
  walk.te = After(10, function()
    walk.te = nil
    if not IsTestMode() and not walk.lk and IsEnabled() and not IsChanBlocked()
      and walk.sl and walk.sl == slot
      and not (lastOwnEchoAt > 0 and lastOwnEchoAt >= walk.ja)
      and not (lastOtherHeardAt > 0 and lastOtherHeardAt >= walk.ja)
    then
      SkipSlot(slot, true)
    end
  end)
end

local function LockSlot(slot)
  local epoch = OS.Epoch()
  if walk.lk and (walk.sl ~= slot or (epoch >= walk.lw and epoch - walk.lw < 60)) then
    return
  end
  local chanName = SlotName(slot)
  if not chanName or GetChannelIdByName(chanName) <= 0 then
    return
  end
  OS.EnsureDB()
  local dbStats = OS.db.stats
  dbStats.nativeLiveChannel = TYPE(dbStats.nativeLiveChannel) == "table" and dbStats.nativeLiveChannel or {}
  dbStats.nativeLiveChannel[LiveChannelDbKey()], walk.lw = { name = chanName, slot = slot, ts = epoch }, epoch
  if walk.lk then
    return
  end
  walk.ch, walk.sl, walk.lk, walk.mn, walk.qp, walk.i, walk.sk[slot] = chanName, slot, true, false, {}, slot, nil
  StopTimersAndProbe()
  ClearRefusal()
  EmitNetworksChanged()
end

JoinSlot = function(slot)
  if loginDeferred or PlayerFaction() == "" then
    return 0, "login_deferred"
  end
  local chanName, prevChan = SlotName(slot), walk.ch
  if not chanName then
    return 0, "no_faction"
  end
  CancelPendingLeave("opensummon*")
  walk.lc = chanName
  local cid = GetChannelIdByName(chanName)
  if cid <= 0 then
    local now = Now()
    if walk.nj - now > 0.05 then
      if not walk.tw then
        ScheduleWalk()
      end
      return 0, "throttled"
    end
    local cap, slotStats = Num(OS.channelCap, 20), GetChannelSlotStats()
    if slotStats.count >= cap then
      -- Free stale OpenSummon* channels before reporting a WoW channel-cap refusal.
      local freed, targetLower = false, chanName:lower()
      ScanChanList(function(_, existingName, disabled)
        local lowerName = existingName:lower()
        local lastLeftAt = walk.slL and walk.slL[lowerName]
        if not disabled and lowerName ~= targetLower and FindSlot(existingName)
          and not (lastLeftAt and now >= lastLeftAt and now - lastLeftAt < 120)
          and LeaveChan(existingName)
        then
          walk.slL = walk.slL or {}
          walk.slL[lowerName] = now
          freed = true
        end
      end)
      if (freed and GetChannelSlotStats() or slotStats).count >= cap then
        if freed then
          walk.ch, walk.sl = nil, nil
          ScheduleWalk()
        else
          HandleCapHit()
        end
        return 0, "channel_cap"
      end
    end
    walk.tw, walk.nj = CancelTimer(walk.tw), now + 4
    local joinErr
    cid, joinErr = OS.JoinChan(chanName)
    if joinErr == "channel_cap" then
      HandleCapHit()
      return 0, "channel_cap"
    end
  end
  if cid > 0 then
    ClearLoginDefer()
    ClearRefusal()
    loginSettled = true
    walk.tp, walk.wi = CancelTimer(walk.tp), true
    local prevSlot = walk.sl
    if prevSlot ~= slot then
      if prevSlot then
        adapter.ResetReachProofs()
      end
      walk.ja = Now()
    end
    walk.ch, walk.sl, walk.i, walk.mn, walk.sk[slot] = chanName, slot, slot, false, nil
    HideAddonChannel(chanName)
    if prevChan and prevChan ~= chanName and GetChannelIdByName(prevChan) > 0 then
      LeaveChan(prevChan)
    end
    StartEchoTimeout(slot)
    if walk.ps ~= slot then
      walk.ps = slot
      adapter:Ping()
    end
    -- Re-announce active shift immediately after migrating slots so peers see the new channel.
    if prevSlot and prevSlot ~= slot and IsDriverBroadcasting() then
      adapter:BroadcastShift(OS.Driver.GetShift())
    end
    EmitNetworksChanged()
    return cid
  end
  walk.mn, walk.tp = false, CancelTimer(walk.tp)
  walk.tp = After(4, function()
    walk.tp = nil
    if not IsTestMode() and not walk.lk and IsEnabled() and not IsChanBlocked() and GetChannelIdByName(chanName) <= 0 then
      if channelCapHit then
        walk.mn = walk.ch == nil
        EmitNetworksChanged()
      elseif walk.ch == nil then
        SkipSlot(slot)
      end
    end
  end)
  wantJoin = true
  return 0
end

local function SyncFaction(skipEnsure)
  local curFaction = PlayerFaction()
  if syncedFaction == curFaction then
    return
  end
  local oldFaction = syncedFaction
  syncedFaction = curFaction
  if oldFaction ~= "A" and oldFaction ~= "H" then
    return
  end
  ResetWalkState()
  if not IsTestMode() then
    ScanChanList(function(_, chanName)
      if FindSlot(chanName, oldFaction) and GetChannelIdByName(chanName) > 0 then
        LeaveChan(chanName)
      end
    end)
  end
  adapter.ResetReachProofs()
  ClearRefusal()
  quietReplyTimer = CancelTimer(quietReplyTimer)
  if host then
    host.ClearAdapterSightings(adapter.id)
  end
  if not skipEnsure and not IsTestMode() and IsEnabled() and (curFaction == "A" or curFaction == "H") then
    EnsureChannel()
  end
  EmitNetworksChanged()
end

local function ResumeAfterDefer()
  if loginDeferred then
    ClearLoginDefer()
    loginSettled = true
    if EnsureChannel() > 0 then
      EmitNetworksChanged()
    end
  end
end

local ArmLoginDefer
do
  local function OnDeferTimeout()
    loginDeferTimer = nil
    ResumeAfterDefer()
  end

  function ArmLoginDefer()
    wantJoin, loginDeferred = true, true
    loginDeferTimer = loginDeferTimer or After(8, OnDeferTimeout)
  end
end

EnsureChannel = function()
  if IsTestMode() or not IsEnabled() then
    ClearLoginDefer()
    return 0, "disabled"
  end
  SyncFaction(true)
  local fac = PlayerFaction()
  if fac ~= "A" and fac ~= "H" then
    wantJoin = true
    return 0, "no_faction"
  end
  local existingCid = walk.ch and not IsSlotSkipped(walk.sl) and GetChannelIdByName(walk.ch) or 0
  if existingCid > 0 then
    ClearLoginDefer()
    ClearRefusal()
    loginSettled = true
    return existingCid
  end
  if channelCapHit then
    return 0, refusedReason or "CHANNEL_FULL"
  end
  if loginDeferred or (not loginSettled and not AreChannelsReady()) then
    ArmLoginDefer()
    return 0, "login_deferred"
  end
  if IsChanBlocked() then
    wantJoin = true
    return 0, "restricted"
  end
  if not walk.wi then
    local epoch = OS.Epoch()
    local liveMap = OS.db and OS.db.stats and OS.db.stats.nativeLiveChannel
    local saved = TYPE(liveMap) == "table" and liveMap[LiveChannelDbKey()]
    local savedSlot = FindSlot(TYPE(saved) == "table" and saved.name or (TYPE(saved) == "string" and saved or nil))
    if savedSlot and IsSlotSkipped(savedSlot) then
      savedSlot = nil
    end
    local savedTs = savedSlot and TYPE(saved) == "table" and Num(saved.ts, 0)
    local fresh = savedTs and savedTs > 0 and epoch >= savedTs and epoch - savedTs <= (savedSlot == 1 and 86400 or 1800)
    walk.i, walk.wi = fresh and savedSlot or (FindLowestJoinedSlot(true) or 1), true
  end
  if FindNextUnskippedSlot() then
    return JoinSlot(walk.i)
  end
  return 0, refusedReason or "refused"
end

-- ==== Wire Codec & Outbound Transport ====

local EncodeWire
do
  local encBuf, tconcat, TruncUtf8 = {}, table.concat, OS.TruncUtf8

  -- Encodes `kind~PROTO~f1~...~fn` and trims D beacons to <= 250 B (note first, then dest down to 8 B).
  function EncodeWire(kind, fields)
    local count = #fields + 2
    encBuf[1], encBuf[2] = kind, OS.PROTO
    for idx = 1, #fields do
      encBuf[idx + 2] = Sanitize(fields[idx], 64)
    end
    local wire = tconcat(encBuf, "~", 1, count)
    if #wire > 250 and kind == "D" then
      if count >= 13 and encBuf[13] ~= "" then
        local over, noteLen = #wire - 250, #encBuf[13]
        encBuf[13] = over >= noteLen and "" or TruncUtf8(encBuf[13], noteLen - over)
        wire = tconcat(encBuf, "~", 1, count)
      end
      if #wire > 250 and count >= 3 and #encBuf[3] > 8 then
        local over, destLen = #wire - 250, #encBuf[3]
        encBuf[3] = TruncUtf8(encBuf[3], MAX(8, destLen - over))
        wire = tconcat(encBuf, "~", 1, count)
      end
    end
    return #wire > 250 and TruncUtf8(wire, 250) or wire
  end
end

local SendChan
do
  local outboxOpts = { adapterId = adapter.id }

  local function OnInvalidChan(badChan)
    if not IsTestMode() and IsEnabled() and walk.ch and not (walk.lk and GetChannelIdByName(walk.ch) > 0)
      and (TYPE(badChan) ~= "string" or badChan == "" or StripChanName(badChan) == walk.ch:lower())
    then
      walk.lk = false
      SkipSlot(walk.sl)
    end
  end

  function SendChan(kind, fields, onSent, explicitChan)
    if not IsEnabled() then
      return false
    end
    if IsTestMode() then
      return true, "test_mode"
    end
    SyncFaction(true)
    local cid, chanName
    if explicitChan then
      cid, chanName = GetChannelIdByName(explicitChan), explicitChan
    else
      cid, chanName = walk.ch and not IsSlotSkipped(walk.sl) and GetChannelIdByName(walk.ch) or 0, walk.ch
      if cid <= 0 then
        local slot, joinedName = FindLowestJoinedSlot(true)
        local joinedCid = joinedName and GetChannelIdByName(joinedName) or 0
        if slot and joinedCid > 0 then
          walk.ch, walk.sl, walk.i, walk.mn, walk.ja = joinedName, slot, slot, false, Now()
          StartEchoTimeout(slot)
          cid, chanName = joinedCid, joinedName
        else
          cid, chanName = EnsureChannel()
          chanName = cid > 0 and FallbackChanName() or chanName
        end
      end
    end
    if cid <= 0 then
      return false, chanName
    end
    outboxOpts.onInvalidChan, outboxOpts.onSent = not explicitChan and OnInvalidChan or nil, onSent
    local ok, err = OS.ChannelOutbox.Enqueue(adapter.prefix, kind, EncodeWire(kind, fields), "CHANNEL", cid, chanName, outboxOpts)
    if ok then
      stats.tx = stats.tx + 1
    end
    return ok, err
  end
end

local function SendWhisper(target, kind, fields)
  if not IsEnabled() then
    return false, "disabled"
  end
  if IsTestMode() then
    return true, "test_mode"
  end
  local cleanTarget = CleanName(target)
  if cleanTarget == "" then
    return false, "target"
  end
  if cleanTarget:find("-", 1, true) then
    local compact = OS.CompactTarget(cleanTarget)
    if compact ~= "" then
      cleanTarget = compact
    end
  end
  local ok, err = OS.SendAddonMsg(adapter.prefix, EncodeWire(kind, fields), "WHISPER", cleanTarget)
  if ok then
    stats.tx = stats.tx + 1
  end
  return ok, err
end

-- ==== Adapter Lifecycle & Outbound TX API ====

function adapter:Init(adapterHost)
  host = adapterHost
  OS.RegisterPrefix(adapter.prefix)
end

function adapter:SetEnabled(on)
  if on then
    OS.RegisterPrefix(adapter.prefix)
    ClearRefusal()
    ResetWalkState()
    SyncFaction(true)
    CancelPendingLeave("opensummon*")
    if not IsTestMode() and EnsureChannel() > 0 then
      self:Ping()
    end
  else
    ClearLoginDefer()
    quietReplyTimer = CancelTimer(quietReplyTimer)
    adapter.ResetReachProofs()
    ResetWalkState()
    if not IsTestMode() then
      ScanChanList(function(_, chanName)
        if FindSlot(chanName) and GetChannelIdByName(chanName) > 0 then
          LeaveChan(chanName)
        end
      end)
    end
  end
end

-- Builds the 19-field OPENSUM v1 `D` payload (wire tokens d[3]..d[21]).
local function BuildShiftFields(shift)
  shift = TYPE(shift) == "table" and shift or {}
  local mapID, px, py = FLOOR(Num(shift.mapID, 0)), Num(shift.x, 0), Num(shift.y, 0)
  if mapID <= 0 and shift.mapID == nil then
    mapID, px, py = OS.Places.Coords()
  end
  local state, seats = Str(shift.state, "open"):lower(), OptNum(shift.seats)
  local classToken, lvl = OS.PlayerClassAndLevel()
  local isLock20 = classToken == "WARLOCK" and lvl >= 20
  local realm = Sanitize(shift.realm or OS.PlayerRealm(), 32)
  if realm == "" then
    realm = Sanitize(OS.DetectRuleset(), 16)
  end
  local rulesetCode, serverId, wlOpen = OS.RulesetCode(), OS.ServerId(), shift.warlockOpen ~= false
  local mageOpen = shift.mageScroll == true and state == "open"
  return {
    shift.dest or "",
    mapID > 0 and mapID or "",
    mapID > 0 and FLOOR(px * 1000 + 0.5) or "",
    mapID > 0 and FLOOR(py * 1000 + 0.5) or "",
    MAX(0, FLOOR(Num(shift.price, 0))),
    (wlOpen and VALID_STATES[state]) and state or "paused",
    seats and MAX(0, FLOOR(seats)) or "",
    MAX(0, FLOOR(Num(shift.queue, 0))),
    shift.faction or PlayerFaction(),
    OS.VERSION,
    shift.note or "",
    "",
    realm,
    (shift.quickRide == true and isLock20 and wlOpen) and "1" or "",
    isLock20 and ("WL:" .. lvl) or "",
    serverId and ((rulesetCode ~= "" and rulesetCode or "@") .. serverId) or "",
    (walk.sl and ((wlOpen and state ~= "paused") or mageOpen)
      and (walk.lk or (lastOwnEchoAt > 0 and Now() - lastOwnEchoAt <= 600))) and walk.sl or "",
    mageOpen and ("M:" .. MIN(999999999, MAX(0, FLOOR(Num(shift.magePrice, 0))))) or "",
    (not wlOpen) and "MO" or "",
  }
end

do
  local function OnShiftSent()
    lastBroadcastAt = Now()
  end

  function adapter:BroadcastShift(shift)
    local ok, err = SendChan("D", BuildShiftFields(shift), OnShiftSent)
    if ok and err == "test_mode" then
      lastBroadcastAt = Now()
    end
    return ok, err
  end
end

function adapter:CloseShift(shift)
  quietReplyTimer, lastQueuePosSent = CancelTimer(quietReplyTimer), {}
  return SendChan("X", { shift and shift.dest or "" })
end

function adapter:BroadcastBounty(place, copper, minsLeft)
  if not IsEnabled() then
    return false, "disabled"
  end
  if IsTestMode() then
    return true, "test_mode"
  end
  local fac, cleanPlace = PlayerFaction(), Sanitize(place, 32)
  if (fac ~= "A" and fac ~= "H") or cleanPlace == "" then
    return false, cleanPlace == "" and "invalid_place" or "no_faction"
  end
  return SendChan("W", {
    cleanPlace,
    MIN(500000, MAX(0, FLOOR(Num(copper, 0)))),
    fac,
    MAX(1, MIN(60, FLOOR(Num(minsLeft, 30)))),
  })
end

function adapter:Ping()
  local fac = PlayerFaction()
  if fac == "" then
    return false, "no_faction"
  end
  return SendChan("Q", { fac, OS.VERSION })
end

function adapter:SendRequest(target, req)
  return SendWhisper(target, "R", {
    req.id,
    req.dest or "",
    req.price or 0,
    req.note or "",
    OS.VERSION,
    req.isMageScroll and "ms" or (req.isQuickRide and "qr" or ""),
  })
end

function adapter:SendAccept(target, reqId, price, eta)
  return SendWhisper(target, "A", { reqId, price or 0, eta or 0 })
end

function adapter:SendDecline(target, reqId, reason)
  if reqId then
    lastQueuePosSent[Str(reqId, "")] = nil
  end
  return SendWhisper(target, "N", { reqId, reason or "busy" })
end

function adapter:SendCancel(target, reqId)
  if reqId then
    lastQueuePosSent[Str(reqId, "")] = nil
  end
  return SendWhisper(target, "C", { reqId })
end

function adapter:SendQueuePos(target, reqId, pos, eta, force)
  local key, posNum = Str(reqId, ""), FLOOR(Num(pos, 0))
  if not force and key ~= "" and lastQueuePosSent[key] == posNum then
    return true
  end
  local ok, err = SendWhisper(target, "P", { reqId, posNum, FLOOR(Num(eta, 0)) })
  if ok and key ~= "" then
    if lastQueuePosSent[key] == nil then
      local count = 0
      for _ in PAIRS(lastQueuePosSent) do
        count = count + 1
      end
      if count >= 50 then
        lastQueuePosSent = {}
      end
    end
    lastQueuePosSent[key] = posNum
  end
  return ok, err
end

function adapter:SendStage(target, reqId, stage, payee, crew)
  local cleanStage = Str(stage, "invited"):lower()
  local fields = { reqId, cleanStage }
  if cleanStage == "done" and reqId then
    lastQueuePosSent[Str(reqId, "")] = nil
  end
  if payee or (TYPE(crew) == "table" and #crew > 0) then
    fields[3] = payee or ""
    if TYPE(crew) == "table" then
      for idx = 1, MIN(6, #crew) do
        fields[3 + idx] = crew[idx] or ""
      end
    end
  end
  return SendWhisper(target, "S", fields)
end

function adapter:SendLanded(target, reqId)
  return SendWhisper(target, "L", { reqId })
end

function adapter:SendSummonAccepted(target, reqId)
  return SendWhisper(target, "Y", { reqId })
end

function adapter.ActiveChannelName()
  SyncFaction(true)
  if walk.ch then
    return walk.ch
  end
  if not walk.wi then
    local _, joinedName = FindLowestJoinedSlot(true)
    if joinedName then
      return joinedName
    end
  end
  return walk.lc or SlotName(1) or ""
end

function adapter.NeedsManualJoin()
  return walk.mn == true and GetChannelIdByName(adapter.ActiveChannelName()) <= 0
end

function adapter.ResetWalk(force)
  if IsTestMode() or (force ~= true and (walk.sl or 0) <= 1 and GetChannelIdByName(walk.ch) > 0) then
    return
  end
  local slot1Name = SlotName(1)
  if force ~= true and GetChannelIdByName(slot1Name) <= 0 then
    if GetChannelIdByName(walk.ch) > 0 then
      WalkProber(1, 1)
    else
      walk.sk[1] = nil
      walk.mn, walk.i, wantJoin = false, 1, true
      if IsEnabled() and not loginDeferred and not channelCapHit and not walk.tp then
        EnsureChannel()
      end
      EmitNetworksChanged()
    end
    return
  end
  if walk.pr == 1 then
    walk.pr = nil
  end
  StopTimersAndProbe()
  ClearRefusal()
  adapter.ResetReachProofs()
  walk.lk, walk.mn, walk.sk, walk.qp, walk.lw, walk.ps, walk.pn, walk.pc = false, false, {}, {}, 0, nil, nil, nil
  local liveMap = OS.db and OS.db.stats and OS.db.stats.nativeLiveChannel
  if TYPE(liveMap) == "table" then
    liveMap[LiveChannelDbKey()] = nil
  end
  walk.i, walk.nj, walk.wi = 1, 0, true
  if force == false then
    if IsEnabled() and GetChannelIdByName(slot1Name) > 0 then
      JoinSlot(1)
    end
  elseif IsEnabled() and not loginDeferred and not IsChanBlocked() then
    JoinSlot(1)
  else
    wantJoin = true
  end
  EmitNetworksChanged()
end

-- Background lower-slot prober: op 0=arm ping/timeout, 1=start probe, 2=abort/skip, 3=promote, 4=look-down.
do
  local function ProbeTimeoutCb()
    WalkProber(2)
  end

  WalkProber = function(op, arg)
    if op == 0 then
      if not walk.pr then
        return
      end
      if arg then
        HideAddonChannel(arg)
        if not walk.pq then
          walk.pq = true
          SendChan("Q", { PlayerFaction(), OS.VERSION }, nil, arg)
        end
      end
      if walk.pr then
        walk.pt = CancelTimer(walk.pt)
        walk.pt = After(10, ProbeTimeoutCb)
      end
    elseif op == 1 then
      if not IsEnabled() or IsTestMode() or loginDeferred or not loginSettled or channelCapHit
        or IsChanBlocked() or walk.pr or GetChannelIdByName(walk.ch) <= 0
        or TYPE(arg) ~= "number" or not walk.sl or arg >= walk.sl
      then
        return
      end
      local chanName = SlotName(arg)
      if not chanName or IsSlotSkipped(arg) then
        return
      end
      local now, cid = Now(), GetChannelIdByName(chanName)
      if cid <= 0 then
        if walk.nj - now > 0.05 or GetChannelSlotStats().full then
          return
        end
        CancelPendingLeave(chanName)
        walk.pr, walk.pq, walk.nj = arg, false, now + 4
        local joinErr
        cid, joinErr = OS.JoinChan(chanName)
        if walk.pr ~= arg then
          return walk.sl == arg
        end
        if cid <= 0 and joinErr then
          walk.pq, walk.pr = false, nil
          return
        end
      else
        walk.pr, walk.pq = arg, false
      end
      if arg == 1 then
        walk.pn = now
      end
      WalkProber(0, cid > 0 and chanName or nil)
      return true
    elseif op == 2 then
      walk.pt = CancelTimer(walk.pt)
      local slot = walk.pr
      walk.pq, walk.pr = false, nil
      if not slot then
        return
      end
      local chanName = SlotName(slot)
      if chanName then
        if arg ~= 0 then
          walk.sk[slot], walk.qp[slot] = Now() + (arg and 1800 or 180), nil
        end
        if slot ~= walk.sl and (GetChannelIdByName(chanName) > 0 or OS.IsChannelDisabled(chanName)) then
          LeaveChan(chanName)
        end
      end
      return true
    elseif op == 3 then
      local slot = walk.pr
      if not slot or not (arg or slot == 1) then
        return
      end
      local prevChan, chanName, now = walk.ch, SlotName(slot), Now()
      if GetChannelIdByName(chanName) <= 0 then
        return
      end
      walk.pt, walk.pq, walk.pr = CancelTimer(walk.pt), false, nil
      walk.ch, walk.sl, walk.lk, walk.wi, walk.lw, walk.ja, walk.pn, lastOwnEchoAt, lastOtherHeardAt =
        chanName, slot, false, true, 0, now, now, arg and 0 or now, arg and now or 0
      HideAddonChannel(chanName)
      if prevChan and prevChan ~= chanName and GetChannelIdByName(prevChan) > 0 then
        LeaveChan(prevChan)
      end
      LockSlot(slot)
      if IsDriverBroadcasting() then
        adapter:BroadcastShift(OS.Driver.GetShift())
      end
      return true
    elseif op == 4 then
      local chanName = walk.lk and not walk.pr and TYPE(arg) == "number" and walk.sl and arg < walk.sl and SlotName(arg)
      if not chanName or Now() - (walk.pc or -999) < 60 or IsSlotSkipped(arg) then
        return
      end
      if WalkProber(1, arg) then
        walk.pc = Now()
        return true
      end
    end
  end
end

function adapter:Stats()
  return {
    rx = stats.rx,
    tx = stats.tx,
    dropped = stats.dropped,
    seen = host and host.GetSightingCount(adapter.id) or 0,
    channel = adapter.ActiveChannelName(),
  }
end

function adapter.ReachFacts()
  local enabled, chanName, isRefused, reason = IsEnabled(), adapter.ActiveChannelName(), CurrentRefusal()
  local joined = enabled and chanName ~= "" and GetChannelIdByName(chanName) > 0
  return {
    enabled = enabled,
    channel = chanName,
    joined = joined,
    locked = enabled and walk.lk == true,
    needsManualJoin = enabled and walk.mn == true and not joined,
    lastOwnEchoAt = lastOwnEchoAt,
    lastOtherHeardAt = lastOtherHeardAt,
    refusedReason = isRefused and reason or nil,
    refusedUntil = isRefused and refusedUntil or 0,
    channelCapHit = channelCapHit,
    loginDeferred = loginDeferred,
    loginSettled = loginSettled,
  }
end

-- ==== Inbound Packet Handlers (HandleMessage Split) ====

local function NoteReachProof(isSelf, slot)
  if slot ~= walk.sl then
    return
  end
  local now = Now()
  local changed = isSelf and (lastOwnEchoAt <= 0 or now - lastOwnEchoAt > 600)
    or (not isSelf and (lastOtherHeardAt <= 0 or now - lastOtherHeardAt > 300))
  if isSelf then
    lastOwnEchoAt = now
  else
    lastOtherHeardAt = now
  end
  if changed then
    EmitNetworksChanged()
  end
end

local function EmitRideEvent(ev)
  stats.rx = stats.rx + 1
  host.OnRideEvent(adapter.id, ev)
end

local function ParseUint(val)
  return TYPE(val) == "string" and OptNum(val:match("^%s*(%d+)%s*$")) or nil
end

local function OnQuietReplyTimer()
  quietReplyTimer = nil
  if IsEnabled() and IsDriverBroadcasting() and Now() - lastBroadcastAt >= 15 then
    adapter:BroadcastShift(OS.Driver.GetShift())
  end
end

-- Replies to channel Q pings only after a 15s broadcast quiet window plus 0.5..2.5s jitter.
local function ScheduleQuietReply()
  if not quietReplyTimer then
    quietReplyTimer = After(MAX(0, 15 - (Now() - lastBroadcastAt)) + 0.5 + math.random() * 2, OnQuietReplyTimer)
  end
end

do
  local IsBlocked = OS.Block.IsBlocked

  local HandleBeaconD
  do
    local beaconSighting = { readOnly = false }

    function HandleBeaconD(parts, ct, chanName, slot, senderFull, senderShort, myFaction, isSelf, learnSelf)
      local fac = Str(parts[11], ""):upper():sub(1, 1)
      local dest = Sanitize(parts[3] or "", 64)
      local price = ParseUint(parts[7])
      if (fac ~= "H" and fac ~= "A") or myFaction == "" or fac ~= myFaction
        or dest == "" or not price or price > 999999999
      then
        RecordDrop()
        return
      end
      local claim, senderKey, driverBlocked = Str(parts[18], ""), Key(senderFull), nil
      if not isSelf then
        if claim ~= "" then
          OS.NoteServerClaim(senderKey, claim)
        end
        local myCode, peerCode = OS.RulesetCode(), claim:match("^([A-Ja-j])%d+$")
        if peerCode then
          peerCode = peerCode:upper()
        else
          local parsed = OS.ParseRuleset(parts[15])
          peerCode = parsed ~= "" and OS.RulesetCode(parsed) or ""
        end
        local sameServer = claim ~= "" and OS.SameServerClaim(claim)
        if ct == "CHANNEL" and not IsBlocked(senderFull) then
          TouchPeerRuleset(senderKey, peerCode, sameServer)
        end
        if myCode ~= "" and peerCode ~= "" and peerCode ~= myCode and not sameServer then
          OS.NoteOtherRuleset(senderShort)
          RecordDrop()
          return
        end
        if (myCode ~= "" and peerCode == myCode) or sameServer then
          OS.ClearOtherRuleset(senderShort)
        end
        if learnSelf then
          TouchPeerRuleset(senderKey, false)
        end
        driverBlocked = IsBlocked(senderFull, "driver")
        if not driverBlocked then
          OS.NotePeerVersion(parts[12], senderKey)
        end
      end
      stats.rx = stats.rx + 1
      local mapID = FLOOR(Num(parts[4], 0))
      local rawState = Str(parts[8], ""):lower()
      local rawSeats = OptNum(parts[9])
      local wlMatch = TYPE(parts[17]) == "string" and parts[17]:match("^WL:(%d+)$")
      local drvLevel = wlMatch and FLOOR(Num(wlMatch, 0)) or nil
      if drvLevel and drvLevel <= 0 then
        drvLevel = nil
      end
      local state = VALID_STATES[rawState] and rawState or "paused"
      local magePrice = TYPE(parts[20]) == "string" and OptNum(parts[20]:match("^M:(%d+)$")) or nil
      if magePrice and magePrice > 999999999 then
        magePrice = 999999999
      end
      local wlOpen = parts[21] ~= "MO"
      local mageScroll = (magePrice ~= nil) and (rawState == "open" or (not wlOpen and rawState == "paused"))
      if not wlOpen then
        state = mageScroll and "open" or (state == "offline" and "offline" or "paused")
      end
      if ct == "CHANNEL" and (isSelf or (not driverBlocked and not OS.IsOtherRuleset(senderShort))) then
        NoteReachProof(isSelf, slot)
        if isSelf and slot == walk.pr then
          WalkProber(3)
        elseif not isSelf and state ~= "offline" then
          OS.NoteChanAct(adapter.id, chanName, "d", senderKey)
        end
      end
      if not isSelf then
        local sighting = beaconSighting
        sighting.name, sighting.rawName = senderShort, senderFull
        sighting.dest, sighting.destWire = dest, dest
        sighting.mapID = mapID
        sighting.x = mapID > 0 and Num(parts[5], 0) / 1000 or 0
        sighting.y = mapID > 0 and Num(parts[6], 0) / 1000 or 0
        sighting.price, sighting.state = price, state
        sighting.seats = rawSeats and MAX(0, FLOOR(rawSeats)) or nil
        sighting.queue, sighting.faction, sighting.note = Num(parts[10], 0), fac, parts[13] or ""
        sighting.quickRide = wlOpen and rawState == "open" and parts[16] == "1" and drvLevel ~= nil and drvLevel >= 20
        sighting.driverClass, sighting.driverLevel = drvLevel and "WARLOCK" or "", drvLevel or 0
        sighting.mageScroll, sighting.magePrice = mageScroll, magePrice or 0
        sighting.warlockOpen, sighting.resting = wlOpen, mageScroll
        if host.ReportDriver(adapter.id, sighting) and ct == "CHANNEL" and not driverBlocked then
          if slot == walk.pr then
            WalkProber(3, 1)
          else
            local peerSlot = state == "open" and ParseUint(parts[19])
            if peerSlot and peerSlot >= 1 and peerSlot <= 400 then
              if walk.lk then
                LockSlot(slot)
                if peerSlot < walk.sl then
                  WalkProber(4, peerSlot)
                end
              elseif peerSlot ~= walk.sl and not IsSlotSkipped(peerSlot)
                and not OS.IsChanBlocked() and not loginDeferred and not channelCapHit
              then
                walk.i, walk.wi = peerSlot, true
                StopTimersAndProbe()
                if JoinSlot(peerSlot) <= 0 and walk.ch then
                  StartEchoTimeout(walk.sl)
                end
              else
                LockSlot(slot)
              end
            else
              LockSlot(slot)
            end
          end
        end
      end
    end
  end

  local function HandlePingQ(parts, ct, chanName, slot, senderFull, senderShort, myFaction, isSelf, learnSelf)
    local fac = Str(parts[3], ""):upper():sub(1, 1)
    if (fac ~= "" and (myFaction == "" or fac ~= myFaction)) or (not isSelf and IsBlocked(senderFull, "rider")) then
      RecordDrop()
      return
    end
    local senderKey = not isSelf and Key(senderFull)
    if learnSelf then
      TouchPeerRuleset(senderKey, false)
    end
    if not isSelf then
      OS.NotePeerVersion(parts[4], senderKey)
    end
    if ct == "CHANNEL" then
      NoteReachProof(isSelf, slot)
      if isSelf then
        if slot == walk.pr then
          WalkProber(3)
        end
      else
        OS.NoteChanAct(adapter.id, chanName, "r", senderKey)
        if not walk.lk or slot == walk.pr then
          local seen = walk.qp[slot] or {}
          walk.qp[slot] = seen
          seen[senderKey] = 1
          local count = 0
          for _ in PAIRS(seen) do
            count = count + 1
          end
          if count >= 2 then
            if slot == walk.pr then
              WalkProber(3, 1)
            else
              LockSlot(slot)
            end
          end
        end
      end
    end
    stats.rx = stats.rx + 1
    if IsTestMode() or not IsDriverBroadcasting() or isSelf then
      return
    end
    if ct == "WHISPER" then
      if OS.Driver.NoteRiderAsk then
        OS.Driver.NoteRiderAsk()
      end
      local riderKey, now = Key(senderShort), Now()
      for k, ts in PAIRS(whisperPingAt) do
        if now - ts >= 60 then
          whisperPingAt[k] = nil
        end
      end
      if riderKey ~= "" and now - (whisperPingAt[riderKey] or -999) >= 10
        and now - lastWhisperReplyAt >= 2
        and SendWhisper(senderFull, "D", BuildShiftFields(OS.Driver.GetShift()))
      then
        whisperPingAt[riderKey], lastWhisperReplyAt = now, now
      end
    else
      ScheduleQuietReply()
    end
  end

  local function HandleWhisperRide(kind, parts, senderFull, senderShort, isSelf, learnSelf)
    local reqId = parts[3]
    if TYPE(reqId) ~= "string" or #reqId ~= 6 or not reqId:find("^[A-Za-z]+$") then
      RecordDrop()
      return
    end
    if #kind == 1 and ("RANCPSLYT"):find(kind, 1, true) then
      if learnSelf then
        TouchPeerRuleset(Key(senderFull), false)
      end
    else
      RecordDrop()
      return
    end
    -- `T` is a silent ruleset/liveness probe (0 rx, 0 drop, 0 reply); remaining kinds drive ride state.
    if kind == "R" then
      stats.rx = stats.rx + 1
      if not isSelf and not IsBlocked(senderFull, "rider") then
        OS.NotePeerVersion(parts[7], Key(senderFull))
      end
      host.OnIncomingRequest(adapter.id, {
        id = reqId,
        rider = senderShort,
        rawRider = senderFull,
        dest = parts[4] or "",
        price = Num(parts[5], 0),
        note = parts[6] or "",
        version = parts[7] or "",
        isQuickRide = parts[8] == "qr",
        isMageScroll = parts[8] == "ms",
      })
    elseif kind == "A" then
      EmitRideEvent({ kind = "A", id = reqId, from = senderShort, price = ParseUint(parts[4]), eta = Num(parts[5], 0) })
    elseif kind == "N" then
      local reason = Sanitize(parts[4] or "", 32)
      EmitRideEvent({ kind = "N", id = reqId, from = senderShort, reason = reason ~= "" and reason or "busy" })
    elseif kind == "C" then
      lastQueuePosSent[reqId] = nil
      EmitRideEvent({ kind = "C", id = reqId, from = senderShort })
    elseif kind == "P" then
      EmitRideEvent({ kind = "P", id = reqId, from = senderShort, pos = Num(parts[4], 0), eta = Num(parts[5], 0) })
    elseif kind == "S" then
      local payee, crew = parts[5] and CleanName(parts[5]) or "", nil
      for idx = 6, 11 do
        if parts[idx] and parts[idx] ~= "" then
          local member = CleanName(parts[idx])
          if member ~= "" then
            crew = crew or {}
            crew[#crew + 1] = member
          end
        end
      end
      EmitRideEvent({
        kind = "S",
        id = reqId,
        from = senderShort,
        stage = parts[4] or "",
        payee = payee ~= "" and payee or nil,
        crew = crew,
      })
    elseif kind == "L" or kind == "Y" then
      EmitRideEvent({ kind = kind, id = reqId, from = senderShort })
    end
  end

  function adapter.HandleMessage(rawMsg, chatType, sender, chanName)
    if not IsEnabled() then
      return
    end
    SyncFaction()
    if IsSecret(rawMsg) then
      RecordDrop()
      return
    end
    local msg = Str(rawMsg, "")
    if msg == "" or #msg > 255 then
      if msg ~= "" then
        RecordDrop()
      end
      return
    end
    local ct = Str(chatType, ""):upper()
    if ct ~= "CHANNEL" and ct ~= "WHISPER" then
      RecordDrop()
      return
    end
    local slot
    if ct == "CHANNEL" then
      if chanName == nil or IsSecret(chanName) then
        RecordDrop()
        return
      end
      slot = FindSlot(chanName)
      if not slot then
        RecordDrop()
        return
      end
    end
    local parts = OS.Split(msg, "~")
    if not parts[1] or Num(parts[2], 0) ~= OS.PROTO then
      RecordDrop()
      return
    end
    local kind, senderFull = parts[1], OS.FullName(sender)
    local senderShort = CleanName(senderFull)
    if senderShort == "" then
      RecordDrop()
      return
    end
    if ct == "CHANNEL" and kind ~= "D" and kind ~= "X" and kind ~= "Q" and kind ~= "W" then
      RecordDrop()
      return
    end
    local myFaction, isSelf = PlayerFaction(), OS.IsSelf(senderFull)
    if ct == "WHISPER" and not isSelf then
      OS.ClearOtherRuleset(senderShort)
    end
    local learnSelf = ct == "WHISPER" and not isSelf and not IsBlocked(senderFull)
    if kind == "D" then
      HandleBeaconD(parts, ct, chanName, slot, senderFull, senderShort, myFaction, isSelf, learnSelf)
    elseif kind == "X" then
      if OS.IsOtherRuleset(senderShort) then
        return
      end
      stats.rx = stats.rx + 1
      host.RemoveDriver(adapter.id, senderShort)
    elseif kind == "W" then
      local fac, place, copper = Str(parts[5], ""):upper():sub(1, 1), Sanitize(parts[3] or "", 32), OptNum(parts[4])
      if (fac ~= "H" and fac ~= "A") or myFaction == "" or fac ~= myFaction
        or place == "" or not copper or copper < 0 or copper > 500000
        or (not isSelf and IsBlocked(senderFull, "rider"))
      then
        RecordDrop()
        return
      end
      if learnSelf then
        TouchPeerRuleset(Key(senderFull), false)
      end
      if ct == "CHANNEL" then
        NoteReachProof(isSelf, slot)
        if not isSelf then
          OS.NoteChanAct(adapter.id, chanName, "r", Key(senderFull))
        end
      end
      if not isSelf then
        stats.rx = stats.rx + 1
      end
    elseif kind == "Q" then
      HandlePingQ(parts, ct, chanName, slot, senderFull, senderShort, myFaction, isSelf, learnSelf)
    elseif ct == "WHISPER" then
      HandleWhisperRide(kind, parts, senderFull, senderShort, isSelf, learnSelf)
    end
  end
end

-- ==== WoW Events, Periodic Ticker & Registration ====

OS.RegisterEvent("CHAT_MSG_ADDON", function(_, prefix, msg, chatType, sender, _, _, chanNum, chanName)
  if not IsTestMode() and not IsSecret(prefix) and prefix == "OPENSUM" then
    adapter.HandleMessage(msg, chatType, sender, OS.ResolveAddonChan(chanNum, chanName))
  end
end)

local RetryChannel
do
  local function OnServerReadyRetry()
    serverReadyTimer = nil
    ResumeAfterDefer()
  end

  function RetryChannel()
    if not IsTestMode() and IsEnabled() then
      SyncFaction()
      if not IsChanBlocked() then
        if loginDeferred then
          if AreChannelsReady() and not serverReadyTimer then
            serverReadyTimer = After(2, OnServerReadyRetry)
          end
        else
          if wantJoin then
            if (walk.sl or 0) > 1 and not walk.lk and walk.i == 1 then
              JoinSlot(1)
            elseif EnsureChannel() > 0 then
              EmitNetworksChanged()
            end
          end
          if Now() - (walk.pn or walk.ja or 0) >= 180 then
            WalkProber(1, 1)
          end
        end
      end
    end
  end
end

local function OnThrottleTimer()
  walk.tp = nil
  RetryChannel()
end

OS.RegisterEvent("CHANNEL_PASSWORD_REQUEST", function(_, rawChan)
  local slot = not IsTestMode() and IsEnabled() and FindSlot(rawChan)
  if slot then
    OS.HidePwd()
    if slot == walk.pr and slot ~= walk.sl then
      WalkProber(2, 1)
    else
      refusedReason, refusedUntil = "CHANNEL_PASSWORD_REQUEST", Now() + 600
      SkipSlot(slot, true, true)
      EmitNetworksChanged()
    end
  end
end)

OS.RegisterEvent("CHAT_MSG_CHANNEL_NOTICE", function(_, rawEv, _, _, chanDisplay, _, _, _, _, chanBase)
  if IsTestMode() or not IsEnabled() then
    return
  end
  local ev = Str(rawEv, ""):upper()
  local ttl = REFUSAL_TTL[ev]
  if not ttl and ev ~= "YOU_JOINED" and ev ~= "YOU_CHANGED" and ev ~= "YOU_LEFT" then
    return
  end
  if ev == "YOU_LEFT" and channelCapHit then
    ClearRefusal()
    wantJoin = true
    RetryChannel()
  end
  local slot = FindSlot(Str(chanBase, "") ~= "" and chanBase or chanDisplay)
  if not slot then
    if ((ev == "YOU_JOINED" or ev == "YOU_CHANGED") and (loginDeferred or wantJoin))
      or (ev == "YOU_LEFT" and walk.sl and walk.sl > 1 and not walk.pr)
    then
      RetryChannel()
    end
    return
  end
  local chanName = SlotName(slot)
  if ttl then
    if ev == "WRONG_PASSWORD" or ev == "CHANNEL_PASSWORD_REQUEST" then
      OS.HidePwd()
    end
    if slot == walk.pr and slot ~= walk.sl then
      WalkProber(2, ttl >= 600)
      return
    end
    if ev == "CHANNEL_FULL" and GetChannelSlotStats().full then
      HandleCapHit()
      return
    end
    refusedReason, refusedUntil = ev, Now() + ttl
    if ev == "THROTTLED" or ev == "MUTED" or ev == "NO_CHAT_PERMISSION" then
      wantJoin, walk.tw, walk.tp, walk.nj = true, CancelTimer(walk.tw), CancelTimer(walk.tp), MAX(walk.nj, Now() + 10)
      walk.tp = After(10, OnThrottleTimer)
    else
      SkipSlot(slot, true, true)
    end
    EmitNetworksChanged()
    return
  end
  if ev == "YOU_JOINED" or ev == "YOU_CHANGED" then
    if ev == "YOU_JOINED" and walk.lk and (walk.sl or 0) > 1 and not walk.pr and slot == 1 and not IsChanBlocked() then
      walk.pr, walk.pq = 1, false
    end
    if slot == walk.pr and slot ~= walk.sl then
      WalkProber(0, chanName)
      return
    end
    ClearLoginDefer()
    ClearRefusal()
    loginSettled = true
    if walk.lk and walk.ch and walk.sl ~= slot then
      return
    end
    local prevChan = walk.ch
    walk.tp, walk.tw = CancelTimer(walk.tp), CancelTimer(walk.tw)
    if walk.sl ~= slot then
      if walk.sl then
        adapter.ResetReachProofs()
      end
      walk.ja = Now()
    end
    walk.ch, walk.sl, walk.i, walk.wi, walk.mn, walk.sk[slot] = chanName, slot, slot, true, false, nil
    if ev == "YOU_JOINED" then
      HideAddonChannel(chanName)
      if prevChan and prevChan ~= chanName and GetChannelIdByName(prevChan) > 0 then
        LeaveChan(prevChan)
      end
    end
    if not walk.lk then
      StartEchoTimeout(slot)
      if walk.ps ~= slot then
        walk.ps = slot
        adapter:Ping()
      end
    end
    if ev == "YOU_JOINED" and IsDriverBroadcasting() then
      adapter:BroadcastShift(OS.Driver.GetShift())
    end
  elseif ev == "YOU_LEFT" then
    if (walk.sl ~= nil and slot ~= walk.sl) or (walk.sl == nil and IsSlotSkipped(slot)) then
      return
    end
    if OS.WasRecentOwnLeave(chanName, 2) then
      if walk.sl == slot and GetChannelIdByName(chanName) <= 0 then
        walk.ch, walk.sl, walk.lk, walk.ps = nil, nil, false, nil
        adapter.ResetReachProofs()
        walk.i, walk.nj = slot, 0
        EnsureChannel()
      end
    else
      -- Respect manual /leave: clear active channel and suppress auto-rejoin until user re-triggers.
      walk.ch, walk.sl, walk.lk, walk.mn = nil, nil, false, true
      ClearLoginDefer()
      StopTimersAndProbe()
      adapter.ResetReachProofs()
    end
  end
  EmitNetworksChanged()
end)

OS.RegisterEvent("CHAT_MSG_SYSTEM", function(_, rawMsg)
  if IsTestMode() or not IsEnabled() or IsSecret(rawMsg) then
    return
  end
  local msg = Str(rawMsg, "")
  if msg == "" then
    return
  end
  if OS.IsChannelCapMessage(msg) then
    WalkProber(2, 0)
    local activeChan = FallbackChanName()
    if activeChan == "" or GetChannelIdByName(activeChan) <= 0 then
      HandleCapHit()
    else
      OS.NoteChannelCapHit()
      EmitNetworksChanged()
    end
    return
  end
  local player = OS.MatchPlayerNotFound(msg)
  if player then
    local entry = TouchPeerRuleset(Key(player))
    if entry and not entry.ss then
      local age, myCode = Now() - entry.at, OS.RulesetCode()
      if age >= 0 and age <= 15 and not (myCode ~= "" and entry.rc == myCode) then
        OS.NoteOtherRuleset(player)
      end
    end
    host.RemoveDriver(adapter.id, player)
    OS.Emit("DRIVER_UNREACHABLE", player)
  end
end)

for _, evName in ipairs({
  "PLAYER_REGEN_ENABLED",
  "ZONE_CHANGED_NEW_AREA",
  "PLAYER_ENTERING_WORLD",
  "ADDON_RESTRICTION_STATE_CHANGED",
}) do
  OS.RegisterEvent(evName, RetryChannel)
end

OS.RegisterEvent("PLAYER_LOGIN", function()
  if IsTestMode() or not IsEnabled() then
    return
  end
  SyncFaction(true)
  local fac = PlayerFaction()
  if fac ~= "A" and fac ~= "H" then
    wantJoin = true
    return
  end
  local slot, chanName = FindLowestJoinedSlot(true)
  if slot and chanName and GetChannelIdByName(chanName) > 0 then
    loginSettled = true
    walk.ch, walk.sl, walk.i, walk.wi, walk.ja = chanName, slot, slot, true, Now()
    HideAddonChannel(chanName)
    if not IsChanBlocked() then
      StartEchoTimeout(slot)
      adapter:Ping()
    end
  elseif AreChannelsReady() then
    loginSettled = true
    EnsureChannel()
  else
    ArmLoginDefer()
  end
end)

OS.Every(30, function()
  if not IsTestMode() and IsEnabled() and not loginDeferred and not channelCapHit
    and not walk.tp and not walk.tw
    and (wantJoin or (not walk.mn and (not walk.ch or GetChannelIdByName(walk.ch) <= 0)))
  then
    wantJoin = true
    RetryChannel()
  end
  if Now() - (walk.pn or walk.ja or 0) >= 180 then
    WalkProber(1, 1)
  end
end)

OS.AdapterHost.Register(adapter)
